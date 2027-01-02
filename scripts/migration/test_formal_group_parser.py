"""Static transcript fixtures for the project verification parser."""
from contextlib import nullcontext
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import formal_group
from formal_group import native_replay_refusals, parse_list, parse_run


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
PROOF = "proof proofs/P.lean"
NO_PASS = "no stored pass for these inputs"
CHANGED = NO_PASS + "; changed since the last pass: proofs/P.lean"
LOCAL = "; its pass stays with its checkout: "
PRODUCER = " (passed in "
SHARING = "note: passes are not shared: "
SHARED = "/work/builds/shared"
PROJECT = "ab" * 32
FIXED_SHARING_REASONS = (
    "the output directory is outside the build policy",
    "git is unavailable",
    "cannot read the git environment",
    "cannot allocate the git environment",
    "cannot identify a git worktree",
    "cannot identify the git common directory",
    "cannot read the git worktree prefix",
    "cannot resolve the git common directory",
    "cannot allocate the project identity",
    "cannot allocate the shared store path",
)
PROOF_INVENTORY = f"{PROOF}\nraven verify: 1 part, 0 skipped, 0 unresolved\n"
PROOF_LIST = (
    PROOF_INVENTORY
    + f"would run    {PROOF}: {NO_PASS}\n"
    + "raven verify: 1 would run, 0 would be reused\n"
)
PROOF_RUN = (
    PROOF_INVENTORY
    + f"ok      {PROOF} (0.1 s)\n"
    + "raven verify: 1 passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped\n"
    + "raven verify: 1 ran, 0 reused\n"
)


def native_listing(parts, *, misses=(), hits=()):
    unit = "part" if len(parts) == 1 else "parts"
    return (
        "".join(f"{part}\n" for part in parts)
        + f"raven verify: {len(parts)} {unit}, 0 skipped, 0 unresolved\n"
        + "".join(f"would run    {row}\n" for row in misses)
        + "".join(f"would reuse  {row}\n" for row in hits)
        + f"raven verify: {len(misses)} would run, {len(hits)} would be reused\n"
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

    def test_checkout_suffix_preserves_each_prediction_base(self):
        # At N the decorated changed-input and cannot-reuse reasons pass as
        # free text, even with a bad suffix. The other decorated bases fail.
        for base, part, reason in (
            ("--fresh", PROOF, "proofs/P.lean runs Lean code that can name its file"),
            (NO_PASS, PROOF, "proofs/P.lean runs Lean code that can name its file"),
            (CHANGED, PROOF, "proofs/P.lean runs Lean code that can name its file"),
            ("cannot be reused: specs/absent.qnt: expected a source file", MODEL_PART,
             "specs/base.qnt is behind a symbolic link"),
            ("a replay that runs needs it", MODEL_PART, "specs/base.qnt is behind a symbolic link"),
        ):
            label = MODEL if part == MODEL_PART else part
            plain = native_listing((part,), misses=(f"{label}: {base}",))
            valid = plain.replace(f"{label}: {base}\n", f"{label}: {base}{LOCAL}{reason}\n")
            with self.subTest(base=base):
                plan = self.list(valid)
                self.assertTrue(plan.native)
                self.assertEqual(plan, self.list(plain))
                for malformed in ("", "unknown reason", reason + LOCAL + reason):
                    with self.subTest(malformed=malformed), self.assertRaises(ValueError):
                        self.list(valid.replace(LOCAL + reason, LOCAL + malformed))

    def test_checkout_suffix_checks_base_after_removing_display_field(self):
        reason = "proofs/P.lean is behind a symbolic link"
        for base in ("", "--fresh now", "cannot be reused: ", CHANGED.rsplit(": ", 1)[0] + ": ",
                     "a replay that needs it", "unrecognized outcome"):
            with self.subTest(base=base), self.assertRaises(ValueError):
                self.list(native_listing((PROOF,), misses=(f"{PROOF}: {base}{LOCAL}{reason}",)))

    def test_checkout_reason_requires_the_right_relative_path(self):
        for reason in (
            "../shared/P.lean is outside the project",
            "proofs/../../shared/P.lean is outside the project",
            "proofs/link to P.lean is behind a symbolic link",
            "proofs/P.lean runs Lean code that can name its file",
        ):
            with self.subTest(reason=reason):
                self.assertEqual(self.list(PROOF_LIST.replace(NO_PASS, NO_PASS + LOCAL + reason)).hits, set())
        for reason in (
            "proofs/P.lean is outside the project",
            "proofs/..file/P.lean is outside the project",
            "/work/../shared/P.lean is outside the project",
            "../shared/P.lean is behind a symbolic link",
            "/work/proofs/P.lean is behind a symbolic link",
            "/work/proofs/P.lean runs Lean code that can name its file",
            " is outside the project",
            " is behind a symbolic link",
            " runs Lean code that can name its file",
            "proofs/P\x00.lean is behind a symbolic link",
            "proofs/P\x7f.lean is behind a symbolic link",
            "proofs/P.lean is behind a symbolic link and elsewhere",
        ):
            with self.subTest(reason=reason), self.assertRaises(ValueError):
                self.list(PROOF_LIST.replace(NO_PASS, NO_PASS + LOCAL + reason))

    def test_lean_checkout_reason_is_limited_to_lean_kinds(self):
        for part in (PROOF, "definitions proofs/L.lean", BINDING_PART):
            with self.subTest(part=part):
                row = f"{part}: {NO_PASS}{LOCAL}proofs/L.lean runs Lean code that can name its file"
                self.assertEqual(set(self.list(native_listing((part,), misses=(row,))).parts), {part})
        for part in (MODEL_PART, "codegen specs/raven.model.json (specs/m.qnt)"):
            with self.subTest(part=part), self.assertRaises(ValueError):
                row = f"{part}: {NO_PASS}{LOCAL}proofs/L.lean runs Lean code that can name its file"
                self.list(native_listing((part,), misses=(row,)))

    def test_checkout_dependency_requires_one_complete_in_plan_label(self):
        # The extraction label uses Raven's short form when its path is unique.
        extract = "extraction proofs/extracted/Gate.lean"
        variant = MODEL + " (simulate 20x2, runs matching (a: b))"
        ambiguous = "proof proofs/Link.lean is behind a symbolic link"
        dependencies = (extract + " (from examples/gate)", MODEL, variant, "tool quint", ambiguous)
        parts = (*dependencies, PROOF)
        hits = (extract, MODEL + " ()", variant, "tool quint", ambiguous)
        for label in (extract, variant, MODEL + " ()"):
            with self.subTest(label=label):
                row = f"{PROOF}: {NO_PASS}{LOCAL}it needs {label}"
                plan = self.list(native_listing(parts, misses=(row,), hits=hits))
                self.assertEqual(set(plan.parts), set(parts))
                self.assertEqual(plan.hits, set(dependencies))
        for label in (
            "proof other/Outside.lean",
            "proof proofs/Unknown.lean",
            "tool quint",
            PROOF,
            MODEL,
            MODEL + " (simulate 40x2)",
            MODEL + " () extra",
            ambiguous,
        ):
            with self.subTest(label=label), self.assertRaises(ValueError):
                row = f"{PROOF}: {NO_PASS}{LOCAL}it needs {label}"
                listing = native_listing(parts, misses=(row,), hits=hits)
                outside = "not searched other: another checkout; run raven verify there\n"
                self.list(listing.replace("raven verify:", outside + "raven verify:", 1))

    def test_checkout_decorations_are_limited_to_shareable_kinds(self):
        for part in (PROOF, "definitions proofs/L.lean", BINDING_PART, MODEL_PART,
                     "codegen specs/raven.model.json (specs/m.qnt)"):
            with self.subTest(part=part):
                decorated = f"{part}{PRODUCER}/work/second (b?)"
                plan = self.list(native_listing((part,), hits=(decorated,)))
                self.assertEqual(plan, self.list(native_listing((part,), hits=(part,))))
                miss = f"{part}: {NO_PASS}{LOCAL}specs/base.qnt is behind a symbolic link"
                self.assertEqual(self.list(native_listing((part,), misses=(miss,))).hits, set())
        for part in ("setup quint-odin", "tool quint", "extract specs/m.qnt", "extraction specs/m.qnt",
                     "build tests/replay", "vectors specs/m.qnt", REPLAY_PART,
                     "refute specs/m.qnt (bad: simulator, then veil)"):
            with self.subTest(part=part):
                for row in (
                    native_listing((part,), hits=(f"{part}{PRODUCER}/work/peer)",)),
                    native_listing((part,), misses=(f"{part}: {CHANGED}{LOCAL}../P.lean is outside the project",)),
                ):
                    with self.assertRaises(ValueError):
                        self.list(row)

    def test_producer_path_is_only_display_text(self):
        for path in ("/work/second (b", "/work/peer?", "/work/right)paren", "/work/a) trailing words"):
            with self.subTest(path=path):
                plan = self.list(native_listing((PROOF,), hits=(f"{PROOF}{PRODUCER}{path})",)))
                self.assertEqual(plan.hits, {PROOF})
                self.assertEqual(plan.inventory(), {"parts": [PROOF], "skipped": {}})
                self.assertEqual(self.run_transcript(plan, PROOF_RUN), ((1, 0), set(), {PROOF}))
        for row in (
            f"{PROOF}{PRODUCER}work/peer)",
            f"{PROOF}{PRODUCER})",
            f"{PROOF}{PRODUCER}/)",
            f"{PROOF}{PRODUCER}/work/peer",
            f"{PROOF}{PRODUCER}/work//peer)",
            f"{PROOF}{PRODUCER}/work/peer/)",
            f"{PROOF}{PRODUCER}/work/./peer)",
            f"{PROOF}{PRODUCER}/work/../peer)",
            f"{PROOF}{PRODUCER}/work/pe\x01er)",
            f"{PROOF}{PRODUCER}/work/pe\x7fer)",
            f"{PROOF}{PRODUCER}/work/peer{PRODUCER}/work/other))",
            f"{PROOF}{PRODUCER}/work/peer{LOCAL}other)",
            f"proof proofs/Unknown.lean{PRODUCER}/work/peer)",
        ):
            with self.subTest(row=row), self.assertRaises(ValueError):
                self.list(native_listing((PROOF,), hits=(row,)))

    def test_decorations_do_not_disambiguate_labels_or_duplicate_decisions(self):
        ambiguous = f"{PROOF}{PRODUCER}/work/peer)"
        other = PROOF + ": variant"
        for listing in (
            native_listing((ambiguous,), hits=(ambiguous,)),
            native_listing((PROOF, other), misses=(
                f"{other}: --fresh{LOCAL}proofs/P.lean is behind a symbolic link",
                f"{PROOF}: {NO_PASS}",
            )),
            native_listing((MODEL, MODEL_PART), hits=(f"{MODEL}{PRODUCER}/work/peer)", MODEL_PART)),
            native_listing((PROOF, other), hits=(PROOF, ambiguous)),
        ):
            with self.subTest(listing=listing), self.assertRaises(ValueError):
                self.list(listing)

    def test_sharing_note_in_first_slot_does_not_change_decisions(self):
        bare_plan = self.list()
        for reason in FIXED_SHARING_REASONS:
            with self.subTest(reason=reason):
                note = f"{SHARING}{reason}\n"
                self.assertEqual(self.list(LIST.replace(INVENTORY, INVENTORY + note)), bare_plan)
                self.assertEqual(native_replay_refusals(self.log, bare_plan, listing=True), {REPLAY_PART})
                with self.assertRaises(ValueError):
                    self.run_transcript(bare_plan, RUN.replace(INVENTORY, INVENTORY + note))
        for path in (SHARED, f"{SHARED}/{PROJECT}", f"{SHARED}/{PROJECT}/v1",
                     "/work/a cannot be reused: b/shared"):
            with self.subTest(path=path):
                note = f"{SHARING}{path} is not a private directory\n"
                plan = self.list(LIST.replace(INVENTORY, INVENTORY + note))
                self.assertEqual(plan, bare_plan)
                expected = ((2, 1), {MODEL_PART}, {BINDING_PART, REPLAY_PART})
                self.assertEqual(self.run_transcript(plan), expected)
                self.assertEqual(self.run_transcript(bare_plan, RUN.replace(INVENTORY, INVENTORY + note)), expected)
                self.assertEqual(native_replay_refusals(self.log, bare_plan, listing=False), {REPLAY_PART})

    def test_sharing_note_refuses_unknown_reasons_and_bad_paths(self):
        plan = self.list(PROOF_LIST)
        for reason in (
            "", "unknown reason", "git is unavailable right now",
            "work/shared is not a private directory",
            " is not a private directory", "/work/other is not a private directory",
            "/work/sh\x01ared/shared is not a private directory",
            "/work/sh\x7fared/shared is not a private directory",
            f"{SHARED}/{PROJECT[:-1]} is not a private directory",
            f"{SHARED}/{PROJECT.upper()} is not a private directory",
            f"{SHARED}/{PROJECT[:-1]}g/v1 is not a private directory",
            f"{SHARED}/{PROJECT}/v2 is not a private directory",
            f"{SHARED}/{PROJECT}/v1/extra is not a private directory",
        ):
            note = f"{SHARING}{reason}\n"
            with self.subTest(reason=reason):
                with self.assertRaises(ValueError):
                    self.list(PROOF_LIST.replace(PROOF_INVENTORY, PROOF_INVENTORY + note))
                with self.assertRaises(ValueError):
                    self.run_transcript(plan, PROOF_RUN.replace(PROOF_INVENTORY, PROOF_INVENTORY + note))

    def test_sharing_note_requires_exact_native_record_slot(self):
        note = f"{SHARING}{SHARED} is not a private directory\n"
        plan = self.list()
        for transcript in (LIST, RUN):
            first_record = LIST.splitlines(keepends=True)[0]
            for prefix in ("", first_record, INVENTORY + transcript[len(INVENTORY):].splitlines(keepends=True)[0],
                           transcript.removesuffix(SIMULATED), transcript):
                with self.subTest(listing=transcript == LIST, prefix=prefix), self.assertRaises(ValueError):
                    moved = prefix + note + transcript[len(prefix):]
                    if transcript == LIST:
                        self.list(moved)
                    else:
                        self.run_transcript(plan, moved)
            repeated = transcript.replace(INVENTORY, INVENTORY + note * 2)
            with self.subTest(listing=transcript == LIST, repeated=True), self.assertRaises(ValueError):
                if transcript == LIST:
                    self.list(repeated)
                else:
                    self.run_transcript(plan, repeated)
        for listing in (
            PROOF_INVENTORY + note,
            PROOF_INVENTORY + note + "raven verify: 1 would run, 0 would be reused\n",
            (PROOF_INVENTORY + note).replace(PROOF + "\n", PROOF + " would run\n"),
            LIST.replace(INVENTORY, INVENTORY + note).replace(
                f"would reuse  {BINDINGS}", f"would reuse  {BINDINGS}{PRODUCER}/work/peer)"
            ),
            PROOF_LIST.replace(PROOF_INVENTORY, PROOF_INVENTORY + note).replace(
                NO_PASS, NO_PASS + LOCAL + "proofs/P.lean is behind a symbolic link"
            ),
        ):
            with self.subTest(listing=listing), self.assertRaises(ValueError):
                self.list(listing)

    def test_shared_listing_preserves_mixed_reversed_and_fresh_decisions(self):
        decorated = LIST.replace(
            f"would reuse  {BINDINGS}", f"would reuse  {BINDINGS}{PRODUCER}/work/second (b)"
        ).replace("its command\n", "its command" + LOCAL + "specs/base.qnt is behind a symbolic link\n")
        plan = self.list(decorated)
        self.assertEqual(native_replay_refusals(self.log, plan, listing=True), {REPLAY_PART})
        self.assertEqual(plan, self.list())
        self.assertEqual(plan.hits, {BINDING_PART})
        reversed_run = RUN.replace(f"reused  {MODEL}", f"reused  {BINDINGS}").replace(
            f"ok      {BINDINGS} (1.1 s)", f"ok      {MODEL} (8.0 s)"
        )
        fresh_run = RUN.replace(f"reused  {MODEL}\n", "").replace(
            f"ok      {BINDINGS}", f"ok      {MODEL} (3.7 s)\nok      {BINDINGS}"
        ).replace("2 ran, 1 reused", "3 ran, 0 reused")
        for transcript, fresh, expected in (
            (RUN, False, ((2, 1), {MODEL_PART}, {BINDING_PART, REPLAY_PART})),
            (reversed_run, False, ((2, 1), {BINDING_PART}, {MODEL_PART, REPLAY_PART})),
            (fresh_run, True, ((3, 0), set(), {BINDING_PART, MODEL_PART, REPLAY_PART})),
        ):
            with self.subTest(fresh=fresh, expected=expected):
                self.assertEqual(self.run_transcript(plan, transcript, fresh=fresh), expected)
                self.assertEqual(native_replay_refusals(self.log, plan, listing=False), {REPLAY_PART})
                self.assertEqual(plan.hits, {BINDING_PART})
        with self.assertRaises(ValueError):
            self.run_transcript(plan, reversed_run, fresh=True)
        for row, replacement in (
            (f"reused  {MODEL}", f"reused  {MODEL}{PRODUCER}/work/peer)"),
            (f"ok      {BINDINGS}", f"ok      {BINDINGS}{PRODUCER}/work/peer)"),
        ):
            with self.subTest(replacement=replacement), self.assertRaises(ValueError):
                self.run_transcript(plan, RUN.replace(row, replacement))

    def test_shared_listing_preserves_reordered_all_reused_variants(self):
        first = MODEL + " (simulate 10x2, runs matching (a: b))"
        second = MODEL + " (simulate 20x2, 1 run)"
        displayed = f"{first}{PRODUCER}/work/peer)"
        for hits in ((displayed, second), (second, displayed)):
            with self.subTest(hits=hits):
                plan = self.list(native_listing((first, second), hits=hits))
                self.assertEqual(set(plan.parts), {first, second})
                self.assertEqual(plan.hits, {first, second})
                self.assertEqual(native_replay_refusals(self.log, plan, listing=True), set())
                run = (
                    f"{second}\n{first}\nraven verify: 2 parts, 0 skipped, 0 unresolved\n"
                    f"reused  {second}\nreused  {first}\n"
                    "raven verify: 2 passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped\n"
                    "raven verify: 0 ran, 2 reused\n"
                )
                self.assertEqual(self.run_transcript(plan, run), ((0, 2), {first, second}, set()))
                self.assertEqual(native_replay_refusals(self.log, plan, listing=False), set())

    def test_decorated_empty_variant_alias_still_selects_the_original_label(self):
        displayed = f"{MODEL} (){PRODUCER}/work/peer)"
        plan = self.list(native_listing(
            (MODEL, MODEL_PART), misses=(f"{MODEL_PART}: {NO_PASS}",), hits=(displayed,)
        ))
        self.assertEqual(set(plan.parts), {MODEL, MODEL_PART})
        self.assertEqual(plan.hits, {MODEL})

    def test_damaged_store_after_totals_refuses_dispatch_without_pass_index(self):
        fault = f"note: cannot store passes in {SHARED}/{PROJECT}/v1\n"
        list_args = ["verify", "--list", "proofs/P.lean"]
        for name, listing, expected_calls in (
            ("miss", PROOF_LIST, [list_args, ["verify", "--jobs", "1", "proofs/P.lean"]]),
            ("bare-hit-without-origin", native_listing((PROOF,), hits=(PROOF,)),
             [list_args, list_args, ["verify", "--fresh", "--jobs", "1", "proofs/P.lean"]]),
        ):
            with self.subTest(name=name):
                self.assert_damaged_store_dispatch(name, listing, fault, expected_calls)

        plan = self.list()
        with self.assertRaisesRegex(ValueError, "cannot store passes in"):
            self.run_transcript(plan, RUN + fault)

    def assert_damaged_store_dispatch(self, name, listing, fault, expected_calls):
        root = self.log.parent / name
        store = root / "evidence"
        raven = root / "raven"
        proof = root / "proofs/P.lean"
        proof.parent.mkdir(parents=True)
        proof.write_text("")
        invocations = []

        def run(argv, _timeout, out, *, cwd, separate):
            self.assertEqual(cwd, root)
            self.assertTrue(separate)
            self.assertEqual(argv[0], str(raven))
            invocations.append(argv[1:])
            out.write_text(listing if "--list" in argv else PROOF_RUN + fault)
            out.with_name("stderr.log").write_text("")
            return 0

        formal = SimpleNamespace(
            ROOT=root, mandatory_fresh=lambda: False, selected_raven=lambda: (raven, None),
            store_path=lambda: store, checks=SimpleNamespace(slot_directory=lambda: root),
            budget=nullcontext, locked=nullcontext, run=run,
        )
        raven.touch()
        with (
            patch.dict("os.environ", {"RAVEN_ODIN_FLAGS": "", "NOKO_FORMAL_GROUP_HISTORY": ""}),
            patch.object(formal_group, "capture", return_value={
                PROOF: ("synthetic", {"dependencies": [], "options": {}}),
            }),
            patch.object(formal_group, "show"),
        ):
            with self.assertRaisesRegex(ValueError, r"cannot store passes in .*; group log "):
                formal_group.dispatch(formal, "fixture", {"fixture": (("proof", "proofs/P.lean"),)})
        self.assertEqual(invocations, expected_calls)
        [receipt] = store.glob("group.*/result.json")
        row = json.loads(receipt.read_text())
        self.assertEqual(row["exit"], 1)
        self.assertEqual(row["execution"]["exit"], 0)
        self.assertIn(fault.strip(), row["error"])
        self.assertTrue(Path(row["execution"]["streams"]["stdout"]["path"]).read_text().endswith(fault))
        self.assertEqual(list(store.glob("group-pass-*.json")), [])
