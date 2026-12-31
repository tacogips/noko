"""Exercise formal.py group with native Raven inventories and verdict rows."""
from contextlib import nullcontext
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import formal
import formal_evidence
import formal_group


class NativeOriginTests(unittest.TestCase):
    proof = "proof A.lean"
    other = "proof B.lean"
    model = "model M.qnt (simulate 10x2, 1 run)"

    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.store = self.root / "evidence"
        self.raven = self.root / "raven"
        self.raven.write_bytes(b"pinned tool")
        (self.root / "home").mkdir()
        self.config = {"version": 1, "models": {"M.qnt": {"samples": 10, "steps": 2}}}
        self.save_config()
        (self.root / "A.lean").write_text("theorem a : True := trivial\n")
        (self.root / "B.lean").write_text("theorem b : True := trivial\n")
        (self.root / "M.qnt").write_text(
            "module M { run helper(x) = x\n run sample_run = helper(true) }\nmodule Other {}\n")
        self.commands = []
        self.enterContext(patch.dict(os.environ, {
            "HOME": str(self.root / "home"), "NOKO_FORMAL_CACHE": str(self.store),
            "NOKO_CHECK_SLOTS": str(self.root / "slots"), "PATH": str(self.root),
        }, clear=True))
        self.enterContext(patch.object(formal, "ROOT", self.root))
        self.enterContext(patch.object(formal, "selected_raven", return_value=(self.raven, self.root)))
        self.enterContext(patch.object(formal, "selected_revision", return_value="fixture-pin"))
        self.enterContext(patch.object(formal, "budget", return_value=nullcontext()))
        self.enterContext(patch.object(formal, "run", side_effect=self.run_recording))
        self.enterContext(patch.object(formal_group, "show"))

    def save_config(self):
        (self.root / "raven.json").write_text(json.dumps(self.config))

    def run_recording(self, command, seconds, stdout, **settings):
        self.assertTrue(self.commands, command)
        argv, transcript, status = self.commands.pop(0)
        self.assertEqual(command, [str(self.raven), "verify", *argv])
        self.assertIsNone(seconds)
        self.assertEqual(settings, {"cwd": self.root, "separate": True})
        stdout.write_text(transcript)
        stdout.with_name("stderr.log").write_text("")
        return status

    def inventory(self, labels):
        return "".join(label + "\n" for label in labels) + (
            f"raven verify: {len(labels)} parts, 0 skipped, 0 unresolved\n")

    def note(self, labels):
        number = sum("(simulate " in label for label in labels)
        if not number:
            return ""
        subject = "model was" if number == 1 else "models were"
        return f'note: {number} {subject} simulated only; "verify" in raven.json adds a model checker\n'

    def listing(self, paths, labels, hits=(), reasons=None):
        reasons = reasons or {}
        transcript = self.inventory(labels)
        for label in labels:
            short = label.split(" (", 1)[0]
            if label in hits:
                transcript += f"would reuse  {short}\n"
            else:
                reason = reasons.get(label, "no stored pass for these inputs")
                transcript += f"would run    {short}: {reason}\n"
        transcript += f"raven verify: {len(labels) - len(hits)} would run, {len(hits)} would be reused\n"
        self.commands.append((["--list", *paths], transcript + self.note(labels), 0))

    def verdict(self, labels, hits=(), reasons=None):
        transcript = self.inventory(labels)
        for label in labels:
            short = label.split(" (", 1)[0]
            if reasons and label in reasons:
                transcript += f"note: {short} cannot be reused: {reasons[label]}\n"
            transcript += f"reused  {short}\n" if label in hits else f"ok      {short} (0.1 s)\n"
        transcript += f"raven verify: {len(labels)} passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped\n"
        return transcript + f"raven verify: {len(labels) - len(hits)} ran, {len(hits)} reused\n" + self.note(labels)

    def execution(self, paths, labels, hits=(), *, fresh=False, reasons=None):
        args = ["--fresh"] if fresh else []
        self.commands.append(([*args, "--jobs", "1", *paths], self.verdict(labels, hits, reasons), 0))

    def group(self):
        return formal.main(["group", "test"])

    def rows(self):
        return [formal_evidence.read(path) for path in sorted(
            self.store.glob("group.*/result.json"), key=lambda path: path.stat().st_mtime_ns)]

    def test_fresh_repair_only_covers_unexplained_hits_on_a_cold_project(self):
        labels = [self.proof, self.other, self.model]
        self.listing(["."], labels, [self.proof])
        self.listing(["A.lean"], [self.proof], [self.proof])
        self.execution(["A.lean"], [self.proof], fresh=True)
        self.listing(["."], labels, [self.proof])
        self.execution(["."], labels, [self.proof])
        self.assertEqual(self.group(), 0)
        self.assertEqual(self.commands, [])
        self.assertEqual(self.rows()[-1]["counts"], [2, 1])

        self.listing(["."], labels, labels)
        self.execution(["."], labels, labels)
        self.assertEqual(self.group(), 0)
        self.assertEqual(self.rows()[-1]["counts"], [0, 3])

    def test_historical_import_requires_an_actual_hit_and_preserves_original_bytes(self):
        labels = [self.proof, self.other, self.model]
        receipt = self.historical_receipt(labels, reused=[self.model])
        with patch.dict(os.environ, NOKO_FORMAL_GROUP_HISTORY=str(receipt)):
            self.listing(["."], labels, [self.proof])
            self.execution(["."], labels, [self.proof])
            self.assertEqual(self.group(), 0)
        row = self.rows()[-1]
        self.assertEqual(set(row["imports"]), {self.proof})
        self.assertEqual(set(row["executed"]), {self.other, self.model})
        archived = Path(row["imports"][self.proof][1]["path"])
        self.assertEqual(archived.read_bytes(), receipt.with_suffix(".log").read_bytes())

        receipt.with_suffix(".log").unlink()
        self.listing(["."], labels, labels)
        self.execution(["."], labels, labels)
        self.assertEqual(self.group(), 0)
        archived.write_text("corrupt\n")
        self.listing(["."], labels, labels)
        self.listing(["A.lean"], [self.proof], [self.proof])
        self.execution(["A.lean"], [self.proof], fresh=True)
        self.listing(["."], labels, labels)
        self.execution(["."], labels, labels)
        self.assertEqual(self.group(), 0)
        self.assertEqual(self.commands, [])

    def historical_receipt(self, labels, *, reused=()):
        receipt = self.root / "history.json"
        log = receipt.with_suffix(".log")
        log.write_text(self.verdict(labels, reused))
        plan, _, _ = formal_group.read_inventory(iter(log.read_text().splitlines()), legacy=False)
        keys = formal_group.capture(formal, self.raven, self.root, self.config, plan)
        rows = {}
        for label, part in plan.parts.items():
            prefix = "reused  " if label in reused else "ok      "
            rows[part.path] = dict(source=part.path, opts=["verify", "--jobs", "1"],
                                   platform=os.uname().machine, raven="fixture-pin",
                                   tool=formal_evidence.digest(self.raven),
                                   inputs={part.path: formal_evidence.digest(self.root / part.path)},
                                   verdict=[line for line in log.read_text().splitlines()
                                            if line.startswith(prefix + label.split(" (", 1)[0])])
        receipt.write_text(json.dumps(dict(
            cmd=[str(self.raven), "verify", "--jobs", "1", "."], exit=0, started=1, ended=2,
            logHash=formal_evidence.digest(log), entries=rows,
        )))
        receipt.with_suffix(".inputs.json").write_text(json.dumps(dict(
            receiptHash=formal_evidence.digest(receipt), logHash=formal_evidence.digest(log),
            parts={label: formal_group.historic_inputs(inputs) for label, (_, inputs) in keys.items()},
        )))
        return receipt

    def test_historical_reused_row_and_changed_inputs_cannot_be_origins(self):
        labels = [self.proof, self.other, self.model]
        receipt = self.historical_receipt(labels, reused=[self.model])
        (self.root / "A.lean").write_text("theorem a_changed : True := trivial\n")
        with patch.dict(os.environ, NOKO_FORMAL_GROUP_HISTORY=str(receipt)):
            self.listing(["."], labels, [self.proof, self.other, self.model])
            repair_parts = [self.proof, self.model]
            self.listing(["A.lean", "M.qnt"], repair_parts)
            self.execution(["A.lean", "M.qnt"], repair_parts, fresh=True)
            self.listing(["."], labels, labels)
            self.execution(["."], labels, labels)
            self.assertEqual(self.group(), 0)
        self.assertEqual(set(self.rows()[-1]["imports"]), {self.other})
        self.assertEqual(self.commands, [])

    def test_prediction_that_runs_does_not_adopt_history(self):
        labels = [self.proof, self.other, self.model]
        receipt = self.historical_receipt(labels)
        with patch.dict(os.environ, NOKO_FORMAL_GROUP_HISTORY=str(receipt)):
            self.listing(["."], labels, [self.proof])
            self.execution(["."], labels)
            self.assertEqual(self.group(), 0)
        self.assertEqual(self.rows()[-1]["imports"], {})

    def test_replay_refusal_stays_in_receipt_and_never_publishes_a_pass_index(self):
        package = self.root / "replay"
        package.mkdir()
        (package / "main.odin").write_text("package main\n")
        self.config["replays"] = {"replay": {"models": ["M.qnt"], "inputs": []}}
        self.save_config()
        replay = "replay replay (M.qnt)"
        labels = ["build replay", self.model, replay]
        reason = "dependency build replay has no key"
        self.listing(["."], labels, reasons={replay: f"cannot be reused: {reason}"})
        self.execution(["."], labels, reasons={replay: reason})
        self.assertEqual(self.group(), 0)
        row = self.rows()[-1]
        self.assertIn(replay, row["executed"])
        self.assertEqual(row["nonreusableReplays"], [replay])
        self.assertFalse((self.store / f"group-pass-{row['parts'][replay]['key']}.json").exists())

        self.listing(["."], labels, reasons={replay: f"cannot be reused: {reason}"})
        self.execution(["."], labels, [replay])
        with self.assertRaisesRegex(ValueError, "inputs it could not classify"):
            self.group()
        self.assertEqual(self.commands, [])

    def test_captures_model_modules_counts_and_replay_dependency_files(self):
        package = self.root / "replay"
        package.mkdir()
        (package / "main.odin").write_text('package main\nimport "../vendor/used/pkg"\n')
        used = self.root / "vendor/used/pkg"
        used.mkdir(parents=True)
        (used / "dependency.odin").write_text('package dep\ncontent :: #load("used.txt", string)\n')
        (used / "used.txt").write_text("linked input")
        extra = self.root / "vendor/unrelated"
        extra.mkdir()
        (extra / "scratch.odin").write_text("unrelated source")
        (package / "fixture.itf.json").write_text("{}")
        labels = [
            "build replay", self.model,
            "replay replay (M.qnt)", "replay replay (1 checked-in trace)",
        ]
        plan, _, _ = formal_group.read_inventory(iter(self.inventory(labels).splitlines()), legacy=False)
        plan.native = True
        config = {**self.config, "replays": {"replay": {"models": ["M.qnt"], "inputs": []}}}
        before = formal_group.capture(formal, self.raven, self.root, config, plan)
        model = before[self.model][1]["options"]["recipe"]
        self.assertEqual(model, {"main": "M", "checkMain": "Other", "samples": 10, "steps": 2,
                                 "traces": 100, "namedRunTraces": 1})
        self.assertEqual(before[labels[-1]][1]["argv"], ["<private>/runner", "replay/fixture.itf.json"])
        undeclared = {**config, "replays": {"replay": {"models": ["M.qnt"]}}}
        undeclared_keys = formal_group.capture(formal, self.raven, self.root, undeclared, plan)
        self.assertEqual(undeclared_keys[labels[-1]][1]["runtime"], "native-classification-required")
        self.assertNotIn("inputs", undeclared_keys[labels[-1]][1]["options"]["replays"])
        (extra / "scratch.odin").write_text("unrelated change")
        self.assertEqual(before, formal_group.capture(formal, self.raven, self.root, config, plan))
        (used / "used.txt").write_text("changed linked input")
        after = formal_group.capture(formal, self.raven, self.root, config, plan)
        self.assertEqual(before[self.model], after[self.model])
        for label in (labels[0], *labels[2:]):
            self.assertNotEqual(before[label][0], after[label][0])


if __name__ == "__main__":
    unittest.main()
