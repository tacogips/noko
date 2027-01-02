"""Exercise formal.py group with native Raven inventories and verdict rows."""
from contextlib import chdir, nullcontext, redirect_stderr, redirect_stdout
import io
import json
import os
import shutil
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import formal
import formal_evidence
import formal_group
import formal_origin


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
        self.enterContext(patch.object(subprocess, "Popen", side_effect=AssertionError("unexpected subprocess")))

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


    def shared_listing(self, paths, labels, hits, producer, shared):
        self.listing(paths, labels, hits)
        argv, transcript, status = self.commands[-1]
        for label in shared:
            record = f"would reuse  {label.split(' (', 1)[0]}"
            self.assertEqual(transcript.splitlines().count(record), 1)
            transcript = transcript.replace(f"{record}\n", f"{record} (passed in {producer})\n", 1)
        self.commands[-1] = argv, transcript, status

    def test_sibling_publication_after_list_leaves_gap_until_separate_invocation(self):
        labels = [self.proof, self.other, self.model]
        producer = self.root / "second (b"
        self.listing(["."], labels)
        self.execution(["."], labels, [self.proof])
        with self.assertRaisesRegex(
            ValueError, r"Raven reused parts without executed origins: proof A\.lean; group log",
        ):
            self.group()
        self.assertEqual(formal.run.call_count, 2)
        self.assertEqual(self.commands, [])
        project = formal_evidence.key({"project": str(self.root)})
        scope = formal_evidence.key({"project": project, "paths": ["."]})
        gaps = self.store / f"group-gaps-{scope}.json"
        refused, = self.rows()
        self.assertEqual(refused["exit"], 1)
        self.assertEqual(refused["counts"], [2, 1])
        self.assertEqual(refused["executed"], sorted([self.other, self.model]))
        self.assertEqual(refused["origins"], {})
        self.assertEqual(refused["products"], [])
        self.assertEqual(formal_evidence.read(gaps), {"keys": {self.proof: refused["parts"][self.proof]["key"]}})
        self.assertEqual(list(self.store.glob("group-pass-*.json")), [])
        refused_log = Path(refused["execution"]["streams"]["stdout"]["path"])
        refused_manifest = refused_log.parent.parent / "result.json"
        refused_bytes = refused_manifest.read_bytes()

        self.shared_listing(["."], labels, [self.proof], producer, [self.proof])
        self.shared_listing(["A.lean"], [self.proof], [self.proof], producer, [self.proof])
        self.execution(["A.lean"], [self.proof], fresh=True)
        self.listing(["."], labels, [self.proof])
        self.execution(["."], labels, [self.proof])
        self.assertEqual(self.group(), 0)
        self.assertEqual(formal.run.call_count, 7)
        self.assertEqual(self.commands, [])
        _, repair, resumed = self.rows()
        self.assertEqual(repair["paths"], ["A.lean"])
        self.assertTrue(repair["fresh"])
        self.assertEqual(repair["reason"], f"missing executed origin: {self.proof}")
        self.assertEqual(repair["counts"], [1, 0])
        self.assertEqual(repair["executed"], [self.proof])
        self.assertEqual(repair["origins"], {})
        self.assertEqual(resumed["paths"], ["."])
        self.assertFalse(resumed["fresh"])
        self.assertEqual(resumed["counts"], [2, 1])
        self.assertEqual(resumed["executed"], sorted([self.other, self.model]))
        index = self.store / f"group-pass-{repair['parts'][self.proof]['key']}.json"
        repair_log = Path(repair["execution"]["streams"]["stdout"]["path"])
        self.assertEqual(formal_evidence.read(index), {
            "manifest": formal_evidence.describe(repair_log.parent.parent / "result.json"),
        })
        self.assertEqual(resumed["origins"], {self.proof: formal_evidence.read(index)["manifest"]})
        self.assertEqual(resumed["imports"], {})
        self.assertEqual(resumed["nonreusableReplays"], [])
        self.assertEqual(resumed["products"], [])
        self.assertEqual(formal_evidence.read(gaps), {"keys": {}})
        self.assertEqual(refused_manifest.read_bytes(), refused_bytes)

    def test_undecorated_hit_without_executed_origin_requires_same_plan_fresh_run(self):
        (self.root / "B.lean").unlink()
        (self.root / "M.qnt").unlink()
        self.config.pop("models")
        self.save_config()
        labels = [self.proof]
        self.listing(["."], labels, labels)
        self.listing(["A.lean"], labels, labels)
        self.execution(["."], labels, fresh=True)
        self.assertEqual(self.group(), 0)
        self.assertEqual(formal.run.call_count, 3)
        self.assertEqual(self.commands, [])
        repaired, = self.rows()
        self.assertEqual(repaired["paths"], ["."])
        self.assertTrue(repaired["fresh"])
        self.assertEqual(repaired["counts"], [1, 0])
        self.assertEqual(repaired["executed"], labels)
        self.assertEqual(repaired["origins"], {})
        self.assertEqual(repaired["imports"], {})
        self.assertEqual(len(list(self.store.glob("group-pass-*.json"))), 1)

    def test_decorated_model_hit_cannot_borrow_sibling_origin_or_physical_trace(self):
        directory = TemporaryDirectory(suffix=" second (b")
        self.addCleanup(directory.cleanup)
        sibling = Path(directory.name).resolve()
        sibling_store = sibling / "evidence"
        for name in ("M.qnt", "raven.json"):
            shutil.copyfile(self.root / name, sibling / name)
        trace = sibling / ".raven" / "runs" / "sample_run.itf.json"
        trace.parent.mkdir(parents=True)
        trace.write_text('{"vars":["value"],"states":[{"value":true}]}\n')
        with (patch.multiple(self, root=sibling, store=sibling_store),
              patch.object(formal, "ROOT", sibling),
              patch.dict(os.environ, NOKO_FORMAL_CACHE=str(sibling_store))):
            self.listing(["."], [self.model])
            self.execution(["."], [self.model])
            self.assertEqual(self.group(), 0)
            foreign, = self.rows()
        foreign_index = sibling_store / f"group-pass-{foreign['parts'][self.model]['key']}.json"
        foreign_bytes = foreign_index.read_bytes()
        trace_bytes = trace.read_bytes()

        labels = [self.proof, self.other, self.model]
        self.listing(["."], labels)
        self.execution(["."], labels, [self.model])
        with self.assertRaisesRegex(ValueError, "Raven reused parts without executed origins"):
            self.group()
        refused, = self.rows()
        local_key = refused["parts"][self.model]["key"]
        self.assertNotEqual(local_key, foreign["parts"][self.model]["key"])
        local_index = self.store / f"group-pass-{local_key}.json"
        self.assertFalse(local_index.exists())
        shutil.copyfile(foreign_index, local_index)

        self.shared_listing(["."], labels, [self.model], sibling, [self.model])
        self.shared_listing(["M.qnt"], [self.model], [self.model], sibling, [self.model])
        self.execution(["M.qnt"], [self.model], fresh=True)
        self.listing(["."], labels, [self.model])
        self.execution(["."], labels, [self.model])
        self.assertEqual(self.group(), 0)
        self.assertEqual(formal.run.call_count, 9)
        self.assertEqual(self.commands, [])
        _, repair, reused = self.rows()
        self.assertEqual(repair["counts"], [1, 0])
        self.assertEqual(repair["executed"], [self.model])
        self.assertEqual(reused["counts"], [2, 1])
        repair_log = Path(repair["execution"]["streams"]["stdout"]["path"])
        local_manifest = formal_evidence.describe(repair_log.parent.parent / "result.json")
        self.assertEqual(formal_evidence.read(local_index), {"manifest": local_manifest})
        self.assertEqual(reused["origins"], {
            self.model: local_manifest,
        })
        self.assertNotEqual(local_index.read_bytes(), foreign_bytes)
        self.assertEqual(repair["products"], [])
        self.assertEqual(reused["products"], [])
        self.assertFalse((self.root / trace.relative_to(sibling)).exists())
        self.assertEqual(trace.read_bytes(), trace_bytes)
        self.assertEqual(foreign_index.read_bytes(), foreign_bytes)

    def test_reversed_shared_prediction_uses_only_the_checked_local_origin(self):
        labels = [self.proof, self.other, self.model]
        self.listing(["."], labels)
        self.execution(["."], labels)
        self.assertEqual(self.group(), 0)
        cold, = self.rows()
        self.assertEqual(cold["counts"], [3, 0])
        prior = self.store / f"group-pass-{cold['parts'][self.proof]['key']}.json"
        local_origin = formal_evidence.read(prior)["manifest"]

        self.shared_listing(["."], labels, [self.other], self.root / "second (b", [self.other])
        self.execution(["."], labels, [self.proof])
        self.assertEqual(self.group(), 0)
        self.assertEqual(formal.run.call_count, 4)
        self.assertEqual(self.commands, [])
        _, reversed_run = self.rows()
        self.assertEqual(reversed_run["counts"], [2, 1])
        self.assertEqual(reversed_run["executed"], sorted([self.other, self.model]))
        self.assertEqual(reversed_run["origins"], {self.proof: local_origin})
        self.assertEqual(reversed_run["imports"], {})
        self.assertEqual(reversed_run["nonreusableReplays"], [])

    def test_store_failure_after_successful_verdict_refuses_without_index_or_retry(self):
        labels = [self.proof, self.other, self.model]
        note = f"note: cannot store passes in {self.root}/shared/{'a' * 64}/v1"
        self.listing(["."], labels)
        self.commands.append((["--jobs", "1", "."], self.verdict(labels) + note + "\n", 0))
        with self.assertRaisesRegex(ValueError, r"note: cannot store passes in .+; group log") as failure:
            self.group()
        self.assertEqual(formal.run.call_count, 2)
        self.assertEqual(self.commands, [])
        self.assertEqual(list(self.store.glob("group-pass-*.json")), [])
        refused, = self.rows()
        self.assertEqual(refused["exit"], 1)
        self.assertEqual(refused["execution"]["exit"], 0)
        self.assertEqual(refused["execution"]["cleanup"], "complete")
        log = Path(refused["execution"]["streams"]["stdout"]["path"])
        self.assertIn(note, log.read_text().splitlines())
        self.assertIn(note, refused["error"])
        self.assertTrue(str(failure.exception).endswith(f"; group log {log}"))


class DirectOriginTests(unittest.TestCase):
    check = ["raven", "quint", "check", "models/M.qnt"]
    verify = ["raven", "quint", "verify", "models/M.qnt", "--invariant", "safe"]
    combined = ["raven", "quint", "verify", "models/M.qnt", "--invariants", "safe", "defined"]

    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.store = self.root / "store"
        self.slots = self.root / "slots"
        self.home = self.root / "home"
        self.raven = self.root / "raven"
        self.home.mkdir()
        (self.root / "models").mkdir()
        (self.root / "models/M.qnt").write_text('module M { import D.* from "D" }')
        self.dependency = self.root / "models/D.qnt"
        self.dependency.write_text("module D {}")
        for tool in (self.raven, self.root / "quint", self.root / "lean"):
            tool.write_bytes(tool.name.encode())
            tool.chmod(0o700)
        self.enterContext(chdir(self.root))
        self.enterContext(patch.dict(os.environ, {
            "HOME": str(self.home), "PATH": str(self.root), "NOKO_FORMAL_CACHE": str(self.store),
            "NOKO_CHECK_SLOTS": str(self.slots),
        }, clear=True))
        self.enterContext(patch.object(formal, "ROOT", self.root))
        self.enterContext(patch.object(formal, "selected_raven", return_value=(self.raven, self.root)))
        self.enterContext(patch.object(formal, "selected_revision", return_value="fixture-pin"))
        self.enterContext(patch.object(formal, "budget", side_effect=self.budget))
        self.enterContext(patch.object(formal, "ensure_ready"))
        self.enterContext(patch.object(formal, "run", side_effect=self.solver))
        self.enterContext(patch.object(formal_origin, "subprocess",
                                      SimpleNamespace(run=self.wrapper, DEVNULL=subprocess.DEVNULL,
                                                      SubprocessError=RuntimeError)))
        self.children = []
        self.solves = []
        self.statuses = []
        self.budgets = []
        self.before_child = lambda: None
        self.after_child = lambda: None
        self.extra_stderr = b""
        self.stdout = b"fixture output\x00\xff\n"
        self.stderr = b"separate fixture stderr\x00\xff\n"

    def budget(self, retry):
        self.budgets.append(retry)
        return nullcontext()

    def solver(self, argv, limit, output, *, cwd, separate=False):
        self.assertEqual(cwd, self.root)
        self.solves.append((argv, limit, separate))
        status = self.statuses.pop(0)
        output.write_bytes(self.stdout)
        if separate:
            output.with_name("stderr.log").write_bytes(self.stderr)
        if status == 0 and "--out-itf" in argv:
            template = argv[argv.index("--out-itf") + 1]
            Path(template.replace("{seq}", "0").replace("{test}", "case_run")).write_bytes(b'{"fixture": true}')
        return status

    def wrapper(self, argv, *, stdin, stdout, stderr, cwd, env, check):
        self.assertEqual(argv[:3], [formal_origin.sys.executable, "-B", str(Path(formal.__file__).resolve())])
        self.assertEqual(cwd, self.root)
        self.assertEqual(env, dict(os.environ))
        self.assertFalse(check)
        self.children.append(argv)
        self.before_child()
        out, err = io.TextIOWrapper(stdout, write_through=True), io.TextIOWrapper(stderr, write_through=True)
        try:
            with redirect_stdout(out), redirect_stderr(err):
                err.buffer.write(self.extra_stderr)
                try:
                    status = formal.main(argv[3:])
                except (ValueError, OSError) as error:
                    print(f"formal: {error}", file=err)
                    status = 1
        finally:
            out.detach()
            err.detach()
        self.after_child()
        return SimpleNamespace(returncode=128 - status if status < 0 else status)

    def cached(self, argv):
        req = formal_origin.request(argv, None, None)
        key, inputs = formal_origin.fingerprint(req)
        return req, key, inputs

    def journal(self):
        return next((self.store / "direct-receipts").glob("invocation.*"))

    def seeded(self, argv, *, old=False, killed=False, reviewed=False, retry=False):
        req, key, inputs = self.cached(argv)
        if old:
            inputs = formal.transcripts.prior_inputs(inputs)
            key = formal_evidence.key(inputs)
        self.store.mkdir(mode=0o700, exist_ok=True)
        attempt = self.store / (key[:12] + ".seeded")
        attempt.mkdir(mode=0o700)
        log = attempt / "output.log"
        log.write_bytes(self.stdout)
        streams = {"stdout": formal_evidence.describe(log)}
        status = -9 if killed else 0
        manifest = attempt / "result.json"
        formal_evidence.write(manifest, dict(
            key=key, inputs=inputs, result="killed" if killed else "unexpected verdict" if reviewed else "passed",
            exit=1 if reviewed else status, processExit=status, cleanup="complete", streams=streams,
            products=[], reason="", retry=retry, argv=req.argv, started=1, finished=2))
        if req.search:
            folder = self.slots / "formal-search"
            folder.mkdir(mode=0o700, parents=True, exist_ok=True)
            formal_evidence.write(folder / f"search-{req.search}.json", dict(
                state="complete", retry=retry, retryUsed=retry, log=str(log), exit=status,
                streams=streams, started=1, finished=2))
        if not (killed or reviewed):
            formal_evidence.write(self.store / (key + ".json"), {"manifest": formal_evidence.describe(manifest)})
        return manifest

    def test_cold_and_warm_forward_bytes_and_keep_reason_out_of_key(self):
        self.statuses = [0]
        argv = ["--reason", "reviewed explanation", "--stdout", *self.check]
        cold = formal_origin.run(argv, reason="scope")
        warm = formal_origin.run(argv, reason="second scope")
        self.assertEqual([cold["mode"], warm["mode"]], ["executed", "indexed"])
        self.assertEqual(cold["requestedKey"], warm["requestedKey"])
        self.assertEqual(cold["manifest"], warm["manifest"])
        self.assertEqual(len(self.solves), 1)
        self.assertEqual(len(self.children), 2)
        self.assertEqual(self.children[0][-len(self.check):], self.check)
        self.assertIn("reviewed explanation\nscope\nformal-origin:", cold["invocation"]["reason"])
        self.assertEqual(Path(warm["invocation"]["stderr"]["path"]).read_bytes(), self.stderr)
        self.assertIsNone(formal_origin.revalidate(json.loads(json.dumps(warm))))

    def test_concurrent_first_publication_is_a_verified_hit(self):
        self.statuses = [0]
        self.before_child = lambda: self.seeded(self.check)
        receipt = formal_origin.run(self.check)
        self.assertEqual(receipt["mode"], "indexed")
        self.assertEqual(self.statuses, [0])
        self.assertEqual(len(self.children), 1)

    def test_same_bytes_index_replacement_is_rejected(self):
        self.statuses = [0]
        receipt = formal_origin.run(self.check)
        index = self.store / (receipt["requestedKey"] + ".json")
        self.after_child = lambda: formal_evidence.write(index, formal_evidence.read(index), replace=True)
        with self.assertRaisesRegex(ValueError, "index was replaced"):
            formal_origin.run(self.check)
        self.assertEqual(len(self.solves), 1)

    def test_new_release_and_ci_attempts_are_unindexed_and_ignore_same_prefix_decoy(self):
        self.statuses = [0, 0, 0]
        warm = formal_origin.run(self.check)
        key = warm["requestedKey"]
        index = self.store / (key + ".json")
        original_index = index.read_bytes()
        decoy = self.store / (key[:12] + ".decoy")
        decoy.mkdir(mode=0o700)
        def plant_decoy():
            row = formal_evidence.read(Path(warm["manifest"]["path"]))
            row["key"] = key[:12] + "f" * 52
            row["reason"] = self.children[-1][-len(self.check) - 1]
            path = decoy / "result.json"
            formal_evidence.write(path, row, replace=path.exists())
        self.before_child = plant_decoy
        for flag in ("ODIN_CHECK_RELEASE", "CI"):
            with self.subTest(flag=flag), patch.dict(os.environ, {flag: "1"}):
                fresh = formal_origin.run(self.check)
                self.assertEqual(fresh["mode"], "executed")
                self.assertNotEqual(fresh["manifest"], warm["manifest"])
                self.assertEqual(index.read_bytes(), original_index)
                self.assertIsNone(formal_origin.revalidate(fresh))
        self.assertEqual(len(self.solves), 3)

    def test_prior_parser_accepts_only_its_diagnostic_and_leaves_old_bytes(self):
        manifest = self.seeded(self.check, old=True)
        old_bytes = manifest.read_bytes()
        receipt = formal_origin.run(self.check)
        self.assertEqual(receipt["mode"], "previous_pass")
        self.assertNotEqual(receipt["requestedKey"], receipt["originKey"])
        self.assertEqual(manifest.read_bytes(), old_bytes)
        self.assertFalse((self.store / (receipt["requestedKey"] + ".json")).exists())
        self.assertEqual(self.solves, [])
        self.assertIsNone(formal_origin.revalidate(receipt))
        self.extra_stderr = b"unexpected diagnostic\n"
        with self.assertRaisesRegex(ValueError, "wrapper stderr does not match"):
            formal_origin.run(self.check)
        self.assertEqual(self.solves, [])

    def test_combined_review_preserves_process_and_parser_status(self):
        self.stdout = b"holds safe, defined: Veil complete\n"
        manifest = self.seeded(self.combined, old=True, reviewed=True)
        old_bytes = manifest.read_bytes()
        receipt = formal_origin.run(self.combined)
        self.assertEqual(receipt["mode"], "review_combined")
        self.assertEqual(receipt["attempts"][0]["processExit"], 0)
        self.assertEqual(receipt["attempts"][0]["exit"], 1)
        self.assertEqual(receipt["invocation"]["exit"], 0)
        self.assertEqual(self.solves, [])
        self.assertEqual(manifest.read_bytes(), old_bytes)
        self.assertIsNone(formal_origin.revalidate(receipt))
        Path(receipt["review"]["path"]).write_text("{}")
        with self.assertRaisesRegex(ValueError, "review record differs"):
            formal_origin.revalidate(receipt)

    def test_products_preserve_exact_quint_args_and_are_checked_on_consumption(self):
        self.statuses = [0]
        one, two = self.root / "one", self.root / "two"
        one.mkdir()
        two.mkdir()
        command = ["quint", "run", "models/M.qnt", "--backend", "rust", "--seed=12345", "--n-traces", "1"]
        for path in (one, two):
            argv = [*command, "--out-itf", str(path / "{seq}.itf.json")]
            receipt = formal_origin.run(argv, outputs=path)
            self.assertEqual(receipt["inputs"]["argv"], [*command, "--out-itf", "{traces}/{seq}.itf.json"])
            self.assertEqual(receipt["inputs"]["executable"]["invocation"], str(self.root / "quint"))
            self.assertEqual(len(self.solves), 1)
            self.assertIsNone(formal_origin.revalidate(receipt))
        (two / "0.itf.json").write_bytes(b"corrupted")
        with self.assertRaisesRegex(ValueError, "restored formal products differ"):
            formal_origin.revalidate(receipt)
        with self.assertRaisesRegex(ValueError, "destination is not empty"):
            formal_origin.run(argv, outputs=two)

    def test_tool_override_cannot_fingerprint_a_different_raw_quint(self):
        with patch.dict(os.environ, RAVEN_TOOL_QUINT=str(self.raven)):
            with self.assertRaisesRegex(ValueError, "PATH executable"):
                formal_origin.run(["quint", "test", "models/M.qnt", "--backend", "rust"])
        self.assertEqual(self.children, [])

    def test_lean_proof_and_refutation_keep_exact_solver_commands(self):
        (self.root / "Example.lean").write_text("theorem example : True := trivial\n")
        self.stdout = b"violated noLoss: Rust, seed 42\n"
        self.statuses = [0, 0]
        for argv in (["raven", "lean", "prove", "Example.lean"],
                     ["raven", "quint", "refute", "models/M.qnt", "noLoss", "--seed=42",
                      "--sim-samples", "20000", "--sim-steps", "60"]):
            with self.subTest(argv=argv):
                receipt = formal_origin.run(argv)
                self.assertEqual(formal_evidence.read(Path(receipt["manifest"]["path"]))["argv"],
                                 [str(self.raven), *argv[1:]])
                self.assertIsNone(formal_origin.revalidate(receipt))

    def test_origin_argv_must_match_even_with_matching_key_and_transcript(self):
        manifest = self.seeded(self.check)
        row = formal_evidence.read(manifest)
        row["argv"] += ["--main", "Other"]
        formal_evidence.write(manifest, row, replace=True)
        formal_evidence.write(self.store / (row["key"] + ".json"),
                              {"manifest": formal_evidence.describe(manifest)}, replace=True)
        with self.assertRaisesRegex(ValueError, "required verdict for these inputs"):
            formal_origin.run(self.check)
        self.assertEqual(self.solves, [])

    def test_scope_and_limit_are_checked_before_invocation(self):
        for argv in (["group", "test"], ["raven", "quint", "test", "models/M.qnt"],
                     ["--always-run", *self.check], ["--seconds", "181", *self.check]):
            with self.subTest(argv=argv), self.assertRaises(ValueError):
                formal_origin.run(argv)
        self.assertEqual(self.children, [])
        self.statuses = [0]
        formal_origin.run(["--seconds", "181", *self.check], reason="documented long search")
        self.assertEqual(self.solves[0][1], 181)

    def test_dependency_drift_rejected_before_and_after_acceptance(self):
        self.statuses = [0]
        self.after_child = lambda: self.dependency.write_text("module D { val new = 1 }")
        with self.assertRaisesRegex(ValueError, "inputs changed"):
            formal_origin.run(self.check)
        self.assertFalse((self.journal() / "receipt.json").exists())
        self.after_child = lambda: None
        self.statuses = [0]
        receipt = formal_origin.run(self.check)
        self.dependency.write_text("module D {}")
        with self.assertRaisesRegex(ValueError, "receipt inputs changed"):
            formal_origin.revalidate(receipt)

    def test_consumption_rejects_changed_stream_manifest_and_invocation_log(self):
        self.statuses = [0]
        receipt = formal_origin.run(self.check)
        files = [receipt["manifest"], receipt["streams"]["stdout"], receipt["invocation"]["stdout"]]
        for file in files:
            path = Path(file["path"])
            original = path.read_bytes()
            with self.subTest(file=path):
                path.write_bytes(original + b"corrupt")
                with self.assertRaises(ValueError):
                    formal_origin.revalidate(receipt)
                path.write_bytes(original)
        self.assertIsNone(formal_origin.revalidate(receipt))
        ref = receipt["inputs"]["tools"]["evaluator"]["sha256"]
        distribution = self.store / "installed-tools-v1" / f"manifest-{ref}.json"
        distribution.write_text("{}")
        with self.assertRaisesRegex(ValueError, "damaged installed-tool manifest"):
            formal_origin.revalidate(receipt)

    def test_same_invocation_retry_and_later_reuse_keep_original_pair(self):
        self.stdout = b"holds safe: Veil complete\n"
        self.statuses = [-9, 0]
        receipt = formal_origin.run(self.verify)
        self.assertEqual(self.budgets, [False, True])
        self.assertEqual(len(self.children), 1)
        self.assertEqual([row["processExit"] for row in receipt["attempts"]], [-9, 0])
        self.assertEqual([row["retry"] for row in receipt["attempts"]], [False, True])
        # Recover after the adapter backlink is lost and independent fresh
        # history replaces the wrapper's latest record.
        for path in (self.store / "direct-receipts").glob("retry-*.json"):
            path.unlink()
        self.statuses = [0]
        with patch.dict(os.environ, RAVEN_VERIFY_FRESH="1"):
            formal_origin.run(self.verify)
        warm = formal_origin.run(self.verify)
        self.assertEqual(warm["attempts"], receipt["attempts"])
        self.assertIsNone(formal_origin.revalidate(warm))
        Path(warm["attempts"][0]["streams"]["stdout"]["path"]).unlink()
        with self.assertRaises(ValueError):
            formal_origin.run(self.verify)
        self.assertEqual(len(self.solves), 3)

    def test_resumed_retry_links_cross_key_first_attempt_without_a_token(self):
        self.stdout = b"holds safe: Veil complete\n"
        manifest = self.seeded(self.verify, old=True, killed=True)
        self.statuses = [0]
        resumed = formal_origin.run(self.verify)
        self.assertEqual(len(self.solves), 1)
        self.assertEqual(self.budgets, [False, True])
        self.assertEqual(resumed["attempts"][0]["manifest"]["path"], str(manifest))
        self.assertEqual(resumed["attempts"][0]["processExit"], -9)
        self.assertIsNotNone(resumed["retry"]["prior"])
        self.assertEqual(formal_origin.run(self.verify)["attempts"], resumed["attempts"])
        self.assertIsNone(formal_origin.revalidate(resumed))

    def test_legacy_retry_without_independent_first_attempt_is_rejected(self):
        self.stdout = b"holds safe: Veil complete\n"
        self.seeded(self.verify, old=True, retry=True)
        with self.assertRaisesRegex(ValueError, "independently retained prior history"):
            formal_origin.run(self.verify)
        self.assertEqual(self.solves, [])

    def test_timeout_does_not_retry_and_preserves_wrapper_status(self):
        self.statuses = [124]
        for _ in range(2):
            with self.assertRaisesRegex(ValueError, "wrapper exited 124"):
                formal_origin.run(self.verify)
        self.assertEqual(len(self.solves), 1)
        for journal in (self.store / "direct-receipts").glob("invocation.*"):
            result = formal_evidence.read(journal / "invocation.json")
            self.assertEqual(result["exit"], 124)
            self.assertTrue(Path(result["stdout"]["path"]).exists())
            self.assertFalse((journal / "receipt.json").exists())

    def test_second_kill_is_terminal_even_under_mandatory_fresh(self):
        self.statuses = [-9, 137]
        with self.assertRaisesRegex(ValueError, "wrapper exited 137"):
            formal_origin.run(self.verify)
        with patch.dict(os.environ, CI="true"), self.assertRaisesRegex(ValueError, "wrapper exited 137"):
            formal_origin.run(self.verify)
        self.assertEqual(len(self.solves), 2)

    def test_interrupted_history_remains_open(self):
        req, _, _ = self.cached(self.verify)
        folder = self.slots / "formal-search"
        folder.mkdir(mode=0o700, parents=True)
        formal_evidence.write(folder / f"search-{req.search}.json",
                              dict(state="running", retry=False, retryUsed=False,
                                   log=str(self.store / "unpublished/output.log"), started=1))
        with self.assertRaisesRegex(ValueError, "wrapper exited 1"):
            formal_origin.run(self.verify)
        invocation = formal_evidence.read(self.journal() / "invocation.json")
        self.assertIn(b"interrupted with unknown outcome", Path(invocation["stderr"]["path"]).read_bytes())
        self.assertEqual(self.solves, [])

    def test_resumed_kill_driver_maps_and_refusals(self):
        common = {name: formal_origin.PINS[name] for name in ("formal_evidence.py", "formal_toolhash.py")}
        old_bridge = "7a727d4e5c63b141c5e14a78eb396b8cb3b7060afd490179d6c8d4d53a7e9f49"
        allowed = [
            formal_origin.PINS,
            {**formal_origin.PINS, "formal_transcripts.py": old_bridge},
            {**common, "formal_transcripts.py": old_bridge,
             "formal.py": "cec84cad4e71b1d42fae3dc265cf670af9e7bb36131783c7455d8d610a3745d0"},
            {**common, "formal.py": "2e1d00eb5ab76a5a92fa828e01d04b06a5beb582700bbc664d7e36f19d7ccda7"},
        ]
        self.stdout = b"holds safe: Veil complete\n"
        for number, (drivers, change_source, consumed, error) in enumerate([
            *((drivers, False, False, None) for drivers in allowed),
            ({**allowed[2], "formal_transcripts.py": "0" * 64}, False, False, "another search"),
            (allowed[0], True, False, "different search inputs"),
            (allowed[0], False, True, "wrapper exited 137"),
        ]):
            with self.subTest(number=number):
                self.store = self.root / f"store-{number}"
                self.slots = self.root / f"slots-{number}"
                argv = ["--seconds", str(120 + number), *self.verify]
                with patch.dict(os.environ, NOKO_FORMAL_CACHE=str(self.store), NOKO_CHECK_SLOTS=str(self.slots)):
                    req, _, _ = self.cached(argv)
                    original = self.seeded(argv, killed=True)
                    row = formal_evidence.read(original)
                    row["inputs"]["drivers"] = drivers
                    if change_source:
                        row["inputs"]["files"]["models/D.qnt"]["sha256"] = "0" * 64
                    row["key"] = formal_evidence.key(row["inputs"])
                    attempt = self.store / (row["key"][:12] + ".fixture")
                    original.parent.rename(attempt)
                    log = attempt / "output.log"
                    row["streams"]["stdout"] = formal_evidence.describe(log)
                    manifest = attempt / "result.json"
                    formal_evidence.write(manifest, row, replace=True)
                    history = self.slots / "formal-search" / f"search-{req.search}.json"
                    formal_evidence.write(history, dict(formal_evidence.read(history), log=str(log),
                                          streams=row["streams"], retryUsed=consumed, exit=137 if consumed else -9),
                                          replace=True)
                    self.statuses = [] if consumed else [0]
                    if error:
                        with self.assertRaisesRegex(ValueError, error):
                            formal_origin.run(argv)
                    else:
                        receipt = formal_origin.run(argv)
                        self.assertEqual(receipt["retry"]["first"], formal_evidence.describe(manifest))
                        self.assertIsNone(formal_origin.revalidate(receipt))
                    self.assertEqual(self.statuses, [])

    def test_ineligible_commands_keep_exact_indexed_argv(self):
        lean = self.root / "Example.lean"
        lean.write_text("theorem example : True := trivial\n")
        cases = [
            (self.check, b"checked\n"),
            (self.verify, b"holds safe: Veil complete\n"),
            (["raven", "quint", "refute", "models/M.qnt", "safe"], b"violated safe: Rust complete\n"),
            (["quint", "test", "models/M.qnt", "--backend", "rust"], b"tested\n"),
            (["lean", "--run", str(lean)], b"evaluated\n"),
        ]
        with patch.object(formal, "eval_command", return_value=(lean, str(self.root / "lean"), False)):
            for argv, output in cases:
                with self.subTest(argv=argv):
                    self.stdout = output
                    manifest = self.seeded(argv)
                    row = formal_evidence.read(manifest)
                    formal_evidence.write(manifest, dict(row, argv=[*row["argv"], "--foreign"]), replace=True)
                    index = self.store / (row["key"] + ".json")
                    formal_evidence.write(index, {"manifest": formal_evidence.describe(manifest)}, replace=True)
                    original = index.read_bytes()
                    with self.assertRaisesRegex(ValueError, "required verdict for these inputs"):
                        formal_origin.run(["--reuse-only", *argv])
                    self.assertEqual(index.read_bytes(), original)
        self.assertEqual(self.solves, [])
        self.assertFalse(list((self.store / "direct-receipts").glob("portable-*.json")))


class PortableDirectOriginTests(unittest.TestCase):
    check = DirectOriginTests.check
    verify = DirectOriginTests.verify
    proof = ["raven", "lean", "prove", "Proof.lean"]
    budget = DirectOriginTests.budget
    solver = DirectOriginTests.solver
    wrapper = DirectOriginTests.wrapper

    def setUp(self):
        temporary = self.enterContext(TemporaryDirectory())
        self.base = Path(temporary).resolve()
        self.a, self.b = self.base / "origin", self.base / "consumer"
        self.repo = self.base / "repository"
        self.store = self.base / "store"
        self.directory = self.store / "direct-receipts"
        tools = self.base / "tools"
        tools.mkdir()
        quint = tools / "quint"
        quint.write_bytes(b"\x7fELF quint fixture")
        quint.chmod(0o700)
        lean = tools / "lean/bin/lean"
        lean.parent.mkdir(parents=True)
        lean.write_text("Lean fixture")
        lean.chmod(0o700)
        library = lean.parents[1] / "lib/lean"
        library.mkdir(parents=True)
        (library / "Init.olean").write_text("Lean library fixture")
        driver = Path(formal.__file__).resolve()
        git = shutil.which("git")
        self.assertIsNotNone(git)
        self.enterContext(patch.dict(os.environ, {
            "HOME": str(self.base), "PATH": os.pathsep.join((str(tools), str(Path(git).parent))),
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
            "NOKO_FORMAL_CACHE": str(self.store), "NOKO_CHECK_SLOTS": str(self.base / "slots"),
            "RAVEN_TOOL_LEAN": str(lean), "RAVEN_TOOL_QUINT": str(quint),
        }, clear=True))
        self.repo.mkdir()
        self.git(self.repo, "init", "-q")
        relative = Path("scripts/migration/formal.py")
        (self.repo / relative).parent.mkdir(parents=True)
        shutil.copyfile(driver, self.repo / relative)
        (self.repo / "Proof.lean").write_text("theorem example_true : True := trivial\n")
        (self.repo / "models").mkdir()
        (self.repo / "models/M.qnt").write_text("module M {}\n")
        self.git(self.repo, "add", ".")
        self.git(self.repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "fixture")
        for root in (self.a, self.b):
            self.git(self.repo, "worktree", "add", "-qd", str(root), "HEAD")
            self.install(root)
        self.solves, self.statuses, self.budgets, self.children = [], [], [], []
        self.stdout = b"holds safe: Veil complete\n"
        self.stderr = b"separate fixture stderr\x00\xff\n"
        self.extra_stderr = b""
        self.before_child = self.after_child = lambda: None
        self.enterContext(patch.object(formal, "selected_revision", return_value="fixture-pin"))
        self.enterContext(patch.object(formal, "run", side_effect=self.solver))
        self.enterContext(patch.object(formal, "budget", side_effect=self.budget))
        self.enterContext(patch.object(formal, "ensure_ready"))
        self.enterContext(patch.object(formal_origin, "subprocess",
                                      SimpleNamespace(run=self.wrapper, DEVNULL=subprocess.DEVNULL,
                                                      SubprocessError=subprocess.SubprocessError)))

    def git(self, root, *args):
        subprocess.run(["git", "-C", root, *args], check=True, capture_output=True)

    def install(self, root):
        raven = root / "bin/raven"
        raven.parent.mkdir(exist_ok=True)
        raven.write_text(f"Raven fixture at {root}")
        raven.chmod(0o700)
        formal_evidence.write(self.bootstrap(root), dict(
            checkout=str(root), executable=formal_evidence.digest(raven),
            pin="fixture-pin", sources={"main.odin": "source"}, mode="-o:none", recipe="recipe",
            odin=[str(root / "odin"), "compiler digest", "compiler version"]))

    def bootstrap(self, root):
        return root / "bin/.raven-bootstrap.json"

    def in_checkout(self, root):
        from contextlib import ExitStack

        stack = ExitStack()
        with stack:
            self.root = root
            stack.enter_context(chdir(root))
            stack.enter_context(patch.object(formal, "ROOT", root))
            stack.enter_context(patch.object(formal, "__file__", str(root / "scripts/migration/formal.py")))
            stack.enter_context(patch.object(formal, "selected_raven",
                                            return_value=(root / "bin/raven", root / "vendor/raven")))
            return stack.pop_all()

    def invoke(self, root, argv=None, *, reason=None, plain=False):
        argv = self.check if argv is None else argv
        with self.in_checkout(root):
            if not plain:
                return formal_origin.run(argv, reason=reason)
            stream = io.TextIOWrapper(io.BytesIO(), write_through=True)
            with stream, redirect_stdout(stream):
                self.assertEqual(formal.main(argv), 0)

    def revalidate(self, root, receipt):
        with self.in_checkout(root):
            self.assertIsNone(formal_origin.revalidate(receipt))

    def evidence_paths(self, receipt):
        manifest = receipt["manifest"]
        return [self.store / (receipt["requestedKey"] + ".json"), Path(manifest["path"]),
                *(Path(desc["path"]) for desc in receipt["streams"].values())]

    def fresh_exit(self, argv=None, reason=None):
        self.statuses = [0]
        with patch.dict(os.environ, RAVEN_VERIFY_FRESH="1"):
            fresh = self.invoke(self.b, argv, reason=reason)
        self.assertEqual(fresh["mode"], "executed")
        self.assertEqual(self.statuses, [])
        return fresh

    def test_witness_survives_origin_removal_before_and_after_consumption(self):
        self.statuses = [0, 0]
        original = [
            self.invoke(self.a, [*self.check[:-1], str(self.a / self.check[-1])]),
            self.invoke(self.a, ["--stdout", *self.proof]),
        ]
        snapshots = {path: path.read_bytes() for receipt in original for path in self.evidence_paths(receipt)}
        check = self.invoke(self.b, ["--reuse-only", *self.check])
        self.assertEqual(check["manifest"], original[0]["manifest"])
        self.assertEqual(check["mode"], "indexed")
        self.revalidate(self.b, check)
        self.git(self.repo, "worktree", "remove", "--force", str(self.a))
        self.revalidate(self.b, check)
        proof = self.invoke(self.b, ["--reuse-only", "--stdout", *self.proof[:-1], str(self.b / self.proof[-1])])
        self.assertEqual(proof["manifest"], original[1]["manifest"])
        self.assertEqual(proof["mode"], "indexed")
        self.revalidate(self.b, proof)
        self.assertEqual(len(self.solves), 2)
        self.assertEqual({path: path.read_bytes() for path in snapshots}, snapshots)

    def test_plain_foreign_pass_uses_one_explicit_exit_for_normal_and_reuse_only(self):
        self.statuses = [0]
        self.invoke(self.a, plain=True)
        index, = self.store.glob("*.json")
        row, attempt = formal_evidence.origin(index, self.store)
        paths = (index, attempt / "result.json", Path(row["streams"]["stdout"]["path"]))
        snapshots = [path.read_bytes() for path in paths]
        with self.assertRaisesRegex(ValueError, "origin adapter may still be publishing"):
            self.invoke(self.b, reason="blocked consumer")
        fresh = self.fresh_exit(reason="blocked consumer")
        self.assertEqual(self.invoke(self.b, reason="blocked consumer"), fresh)
        self.assertEqual(self.invoke(self.b, ["--reuse-only", *self.check], reason="blocked consumer"), fresh)
        self.revalidate(self.b, fresh)
        third = self.base / "third"
        self.git(self.repo, "worktree", "add", "-qd", str(third), "HEAD")
        self.install(third)
        with self.assertRaisesRegex(ValueError, "missing or invalid explicit fresh receipt pointer"):
            self.invoke(third, ["--reuse-only", *self.check], reason="blocked consumer")
        self.assertEqual(len(self.solves), 2)
        self.assertEqual([path.read_bytes() for path in paths], snapshots)
        self.assertFalse(list(self.directory.glob("portable-*.json")))
        for accepted in self.directory.glob("invocation.*/accepted.json"):
            self.assertFalse(accepted.with_name("receipt.json").exists())

    def test_invalid_witness_exit_and_valid_witness_precedence(self):
        self.statuses = [0]
        origin = self.invoke(self.a)
        witness, = self.directory.glob("portable-*.json")
        content = witness.read_bytes()
        witness.write_text("null")
        with self.assertRaisesRegex(ValueError, "invalid portable witness"):
            self.invoke(self.b)
        fresh = self.fresh_exit()
        self.assertEqual(self.invoke(self.b), fresh)
        witness.write_bytes(content)
        indexed = self.invoke(self.b)
        self.assertEqual(indexed["mode"], "indexed")
        self.assertEqual(indexed["manifest"], origin["manifest"])
        self.revalidate(self.b, indexed)
        self.assertEqual(len(self.solves), 2)

    def test_damaged_pointer_is_skipped_without_rewriting_it(self):
        self.statuses = [0]
        self.invoke(self.a, plain=True)
        self.fresh_exit()
        pointer, = self.directory.glob("own-*.json")
        prefix = pointer.name.rsplit("-", 1)[0]
        malformed = pointer.with_name(prefix + "-" + "0" * 64 + ".json")
        malformed.write_text('{"manifest": null}')
        pointer.write_text("[]")
        with self.assertRaisesRegex(ValueError, "missing or invalid explicit fresh receipt pointer"):
            self.invoke(self.b)
        fresh = self.fresh_exit()
        self.assertEqual(self.invoke(self.b), fresh)
        self.assertEqual(pointer.read_text(), "[]")
        self.assertEqual(malformed.read_text(), '{"manifest": null}')
        self.assertEqual(len(self.solves), 3)

    def test_stopped_publications_stay_unused(self):
        write = formal_evidence.write

        def interrupt(path, row, **kwargs):
            if path.parent == self.directory and path.name.startswith(("own-", "portable-")):
                raise OSError("publication stopped")
            return write(path, row, **kwargs)

        self.statuses = [0, 0]
        with patch.object(formal_evidence, "write", side_effect=interrupt):
            with self.assertRaisesRegex(ValueError, "publication stopped"):
                self.invoke(self.a)
            with patch.dict(os.environ, RAVEN_VERIFY_FRESH="1"):
                with self.assertRaisesRegex(ValueError, "publication stopped"):
                    self.invoke(self.b)
        with self.assertRaisesRegex(ValueError, "missing portable witness"):
            self.invoke(self.b)
        self.assertEqual(len(list(self.directory.glob("invocation.*/receipt.json"))), 2)
        self.assertEqual(list(self.directory.glob("portable-*.json")), [])
        self.assertEqual(list(self.directory.glob("own-*.json")), [])
        self.assertEqual(len(self.solves), 2)

    def test_witness_mutations_refuse_before_and_after_consumption(self):
        self.statuses = [0]
        origin = self.invoke(self.a)
        witness, = self.directory.glob("portable-*.json")
        indexed = self.invoke(self.b)
        original_receipt = Path(formal_evidence.read(witness)["receipt"]["path"])
        journal = original_receipt.parent
        index = self.store / (origin["requestedKey"] + ".json")
        index_bytes = index.read_bytes()
        for path in (witness, original_receipt, journal / "before.json", journal / "after.json",
                     journal / "invocation.json", journal / "stdout.log", journal / "stderr.log"):
            with self.subTest(record=path.name):
                original = path.read_bytes()
                try:
                    path.write_bytes(b"null\n")
                    with self.assertRaisesRegex(ValueError, "invalid portable witness"):
                        self.invoke(self.b, ["--reuse-only", *self.check])
                    with self.assertRaises(ValueError):
                        self.revalidate(self.b, indexed)
                finally:
                    path.write_bytes(original)
        original = formal_evidence.read(witness)
        for delta in (
            {"manifest": dict(origin["manifest"], sha256="0" * 64)},
            {"placement": dict(original["placement"], common=str(self.base))},
            {"placement": dict(original["placement"], worktree=str(self.b))},
            {"placement": {key: value for key, value in original["placement"].items() if key != "worktree"}},
            {"placement": dict(original["placement"], operand=str(self.b / self.check[-1]))},
            {"placement": dict(original["placement"], raven=dict(original["placement"]["raven"],
                                                                  path=str(self.b / "bin/raven")))},
        ):
            with self.subTest(delta=delta):
                formal_evidence.write(witness, dict(original, **delta), replace=True)
                with self.assertRaisesRegex(ValueError, "invalid portable witness"):
                    self.invoke(self.b)
                with self.assertRaises(ValueError):
                    self.revalidate(self.b, indexed)
        formal_evidence.write(witness, original, replace=True)
        with self.assertRaises(ValueError):
            self.revalidate(self.b, {key: value for key, value in indexed.items() if key != "portable"})
        self.assertEqual(index.read_bytes(), index_bytes)
        self.assertEqual(len(self.solves), 1)

    def test_origin_membership_and_placement_are_measured_on_both_sides_of_wrapper(self):
        git = formal.git
        count = 0

        def worktrees(root, *args):
            nonlocal count
            if args == ("worktree", "list", "--porcelain", "-z"):
                count += 1
                if count == 2:
                    return f"worktree {root}\0prunable missing\0\0"
            return git(root, *args)

        self.statuses = [0]
        with patch.object(formal, "git", side_effect=worktrees):
            with self.assertRaisesRegex(ValueError, "placement changed"):
                self.invoke(self.a)
        self.assertEqual(count, 2)
        self.assertFalse(list(self.directory.glob("portable-*.json")))
        self.statuses = [0]
        with patch.object(formal, "git", side_effect=lambda root, *args:
                          "" if args[0] == "worktree" else git(root, *args)):
            self.invoke(self.a, ["--seconds", "179", *self.check])
        self.assertFalse(list(self.directory.glob("portable-*.json")))
        self.statuses = [0]
        # Replacing just the checkout copy leaves the selected executable's key alone.
        moved = self.base / "selected/raven"
        moved.parent.mkdir()
        shutil.copyfile(self.b / "bin/raven", moved)
        self.after_child = lambda: (self.b / "bin/raven").write_bytes(b"replaced")
        with self.in_checkout(self.b), patch.object(formal, "selected_raven",
                                                   return_value=(moved, self.b / "vendor/raven")):
            with self.assertRaisesRegex(ValueError, "placement changed"):
                formal_origin.run(["--seconds", "178", *self.check])
        self.assertFalse(list(self.directory.glob("portable-*.json")))

    def test_separate_clone_cannot_use_witness_or_exit(self):
        self.statuses = [0]
        self.invoke(self.a)
        self.fresh_exit()
        clone = self.base / "clone"
        self.git(self.repo, "clone", "--local", "-q", str(self.repo), str(clone))
        self.install(clone)
        with self.assertRaisesRegex(ValueError, "invalid portable witness.*missing or invalid"):
            self.invoke(clone, ["--reuse-only", *self.check])
        self.assertEqual(len(self.solves), 2)

    def test_bootstrap_and_excluded_settings_do_not_widen_witness(self):
        import sys

        helper = Path(__file__).resolve().parents[1]
        with patch.object(sys, "path", [str(helper), *sys.path]):
            import check_modes

        optimized_flag, = check_modes.given(("-o:speed",))
        self.statuses = [0]
        self.invoke(self.a)
        bootstrap = self.bootstrap(self.b)
        original = formal_evidence.read(bootstrap)
        for delta in (dict(pin="other"), dict(sources={"main.odin": "other"}),
                      dict(mode=optimized_flag), dict(recipe="other"),
                      dict(odin=["odin", "other compiler", "version"]),
                      dict(odin=["odin", "compiler digest", "other version"])):
            with self.subTest(delta=delta):
                formal_evidence.write(bootstrap, dict(original, **delta), replace=True)
                with self.assertRaisesRegex(ValueError, "wrapper exited"):
                    self.invoke(self.b, ["--reuse-only", *self.check])
        formal_evidence.write(bootstrap, original, replace=True)
        self.assertEqual(self.invoke(self.b)["mode"], "indexed")
        for flag in ("RAVEN_OUTPUT_DIR", "NOKO_FORMAL_RAVEN"):
            with self.subTest(flag=flag), patch.dict(os.environ, {flag: str(self.base)}):
                with self.assertRaisesRegex(ValueError, "required verdict for these inputs"):
                    self.invoke(self.b, ["--reuse-only", *self.check])
                with self.assertRaisesRegex(ValueError, "invalid portable witness placement"):
                    self.invoke(self.a, ["--reuse-only", *self.check])
        with self.in_checkout(self.b), patch.object(formal, "selected_raven",
                                                   return_value=(self.b / "bin/raven", self.base / "preview")):
            with self.assertRaisesRegex(ValueError, "required verdict for these inputs"):
                formal_origin.run(["--reuse-only", *self.check])
        bootstrap.unlink()
        with self.assertRaisesRegex(ValueError, "wrapper exited"):
            self.invoke(self.b, ["--reuse-only", *self.check])
        self.assertEqual(len(self.solves), 1)

    def test_exit_is_bound_to_exact_request_and_current_inputs(self):
        self.statuses = [0]
        self.invoke(self.a, plain=True)
        receipt = self.fresh_exit(reason="blocked")
        index = self.store / (receipt["requestedKey"] + ".json")
        original = index.read_bytes()
        for argv, reason in ((self.check, "different reason"),
                             (["bin/raven", *self.check[1:]], "blocked"),
                             ([*self.check[:-1], str(self.b / self.check[-1])], "blocked"),
                             (["--seconds", "180", *self.check], "blocked")):
            with self.subTest(argv=argv, reason=reason):
                with self.assertRaisesRegex(ValueError, "missing or invalid explicit fresh receipt pointer"):
                    self.invoke(self.b, ["--reuse-only", *argv], reason=reason)
        moved = self.base / "relocated/raven"
        moved.parent.mkdir()
        shutil.copyfile(self.b / "bin/raven", moved)
        with self.in_checkout(self.b), patch.object(formal, "selected_raven",
                                                   return_value=(moved, self.b / "vendor/raven")):
            with self.assertRaisesRegex(ValueError, "missing or invalid explicit fresh receipt pointer"):
                formal_origin.run(["--reuse-only", *self.check], reason="blocked")
        with (self.b / self.check[-1]).open("a") as stream:
            stream.write("// changed source\n")
        with self.assertRaisesRegex(ValueError, "wrapper exited"):
            self.invoke(self.b, ["--reuse-only", *self.check], reason="blocked")
        self.assertEqual(index.read_bytes(), original)
        self.assertEqual(len(self.solves), 2)

    def test_exit_rechecks_its_original_evidence_and_the_indexed_pass(self):
        self.statuses = [0]
        self.invoke(self.a, plain=True)
        fresh = self.fresh_exit()
        pointer, = self.directory.glob("own-*.json")
        publication = formal_evidence.read(pointer)
        receipt_path = Path(publication["receipt"]["path"])
        journal = receipt_path.parent
        index = self.store / (fresh["requestedKey"] + ".json")
        index_bytes = index.read_bytes()
        indexed, _ = formal_evidence.origin(index, self.store)
        for path in (receipt_path, Path(fresh["manifest"]["path"]), journal / "invocation.json",
                     journal / "stdout.log", journal / "stderr.log", Path(fresh["streams"]["stdout"]["path"])):
            with self.subTest(path=path):
                original = path.read_bytes()
                try:
                    path.write_bytes(b"null\n")
                    with self.assertRaises(ValueError):
                        self.invoke(self.b, ["--reuse-only", *self.check])
                    with self.assertRaises(ValueError):
                        self.revalidate(self.b, fresh)
                finally:
                    path.write_bytes(original)
        log = Path(indexed["streams"]["stdout"]["path"])
        log.write_bytes(b"damaged indexed stream")
        with patch.object(formal_origin, "find_own_receipt") as lookup:
            with self.assertRaises(ValueError):
                self.invoke(self.b, ["--reuse-only", *self.check])
            lookup.assert_not_called()
        self.assertEqual(index.read_bytes(), index_bytes)
        self.assertEqual(len(self.solves), 2)

    def test_implicit_freshness_and_ineligible_search_have_no_exit_pointer(self):
        self.statuses = [0]
        self.invoke(self.a, plain=True)
        for policy in ("CI", "ODIN_CHECK_RELEASE"):
            with self.subTest(policy=policy):
                self.statuses = [0]
                with patch.dict(os.environ, {policy: "1"}):
                    receipt = self.invoke(self.b)
                self.assertEqual(receipt["mode"], "executed")
                self.assertFalse(list(self.directory.glob("own-*.json")))
                with self.in_checkout(self.b):
                    req = formal_origin.request(self.check, None, None)
                    key, inputs = formal_origin.fingerprint(req)
                    place = formal_origin.placement(req, inputs)
                own = dict(version=1, key=key, argv=self.check, reason=None, placement=place)
                manifest = receipt["manifest"]
                journal = Path(receipt["invocation"]["stdout"]["path"]).parent
                pointer = self.directory / f"own-{formal_evidence.key(own)}-{manifest['sha256']}.json"
                formal_evidence.write(pointer, dict(version=1, request=own, manifest=manifest,
                                      receipt=formal_evidence.describe(journal / "receipt.json")))
                with self.assertRaisesRegex(ValueError, "missing or invalid explicit fresh receipt pointer"):
                    self.invoke(self.b)
                pointer.unlink()
        self.fresh_exit(self.verify)
        self.assertFalse(list(self.directory.glob("own-*.json")))
        self.assertFalse(list(self.directory.glob("portable-*.json")))
        self.assertEqual(len(self.solves), 4)

    def test_dispatch_consumes_local_exit_without_repeating_the_search(self):
        import sys

        helper = Path(__file__).resolve().parents[2] / "tests"
        with patch.object(sys, "path", [str(helper), *sys.path]):
            import proof_dispatch as dispatch

        self.statuses = [0, 0]
        self.invoke(self.a, plain=True)
        search = self.invoke(self.b, self.verify)
        check = dispatch.Producer("check", tuple(self.check), reason="dispatch exit")
        verify = dispatch.Producer("verify", tuple(self.verify))
        source = self.check[-1]
        named = dispatch.Producer(
            "named", ("quint", "test", source, "--backend", "rust", "--seed=123",
                      "--match", "case_run$", "--out-itf", "{output}/{test}.itf.json"),
            dispatch.TraceSet(("state",), (("case_run", 1),), 123, 1024))
        seeded = dispatch.Producer(
            "seeded", ("quint", "run", source, "--backend", "rust", "--seed=123", "--n-traces", "1",
                       "--max-steps", "1", "--max-samples", "1", "--out-itf", "{output}/{seq}.itf.json"),
            dispatch.TraceSet(("state",), ((None, 1),), 123, 1024))

        def plan(name):
            output = self.base / name
            products = output / "products"
            argv = (str(self.b / "bin/raven"), *(str(products / label) for label in ("named", "seeded")))
            command = dispatch.Command("native", argv, self.b, (), (self.b / source,), 1,
                                       products=tuple(dispatch.Use(label, root=products / label)
                                                      for label in ("named", "seeded")),
                                       tests=("fixture.witness",))
            return dispatch.Dispatch(output, checkout=self.b, owner="fixture", revision="fixture",
                                     inputs=(self.b / source,), producers=(check, verify, named, seeded),
                                     commands=(command,))

        with self.in_checkout(self.b), patch.object(dispatch, "_origin", return_value=formal_origin):
            blocked = plan("blocked")
            blocked.produce("verify")
            with self.assertRaisesRegex(ValueError, "missing portable witness"):
                blocked.produce("check")
        fresh = self.fresh_exit(reason=check.reason)
        with self.in_checkout(self.b), patch.object(dispatch, "_origin", return_value=formal_origin):
            session = plan("accepted")
            session.produce("check")
            session.produce("verify")
            self.assertEqual(session._done["producers"]["check"]["origin"], fresh)
            self.assertEqual(session._done["producers"]["verify"]["origin"]["manifest"], search["manifest"])
        self.assertEqual([argv[1:3] for argv, _, _ in self.solves],
                         [["quint", "check"], ["quint", "verify"], ["quint", "check"]])

    def test_foreign_row_argv_cannot_borrow_witness_after_manifest_change(self):
        self.statuses = [0]
        origin = self.invoke(self.a)
        witness, = self.directory.glob("portable-*.json")
        original = formal_evidence.read(witness)
        manifest = Path(origin["manifest"]["path"])
        row = formal_evidence.read(manifest)
        index = self.store / (origin["requestedKey"] + ".json")
        for argv in ([str(self.b / "bin/raven"), *row["argv"][1:]],
                     [*row["argv"][:-1], "models/Other.qnt"], [*row["argv"], "--extra"]):
            with self.subTest(argv=argv):
                formal_evidence.write(manifest, dict(row, argv=argv), replace=True)
                desc = formal_evidence.describe(manifest)
                formal_evidence.write(index, {"manifest": desc}, replace=True)
                copy = witness.with_name(f"portable-{desc['sha256']}.json")
                formal_evidence.write(copy, dict(original, manifest=desc))
                index_bytes = index.read_bytes()
                with self.assertRaisesRegex(ValueError, "portable witness argv differs"):
                    self.invoke(self.b, ["--reuse-only", *self.check])
                self.assertEqual(index.read_bytes(), index_bytes)
        self.assertEqual(len(self.solves), 1)

    def test_same_checkout_witness_accepts_changed_operand_and_selected_path(self):
        self.statuses = [0]
        self.invoke(self.a)
        moved = self.base / "raven-home/raven"
        moved.parent.mkdir()
        shutil.copyfile(self.a / "bin/raven", moved)
        with self.in_checkout(self.a), patch.object(formal, "selected_raven",
                                                   return_value=(moved, self.a / "vendor/raven")):
            argv = ["--reuse-only", *self.check[:-1], str(self.a / self.check[-1])]
            indexed = formal_origin.run(argv)
            self.assertEqual(indexed["mode"], "indexed")
            self.assertIsNone(formal_origin.revalidate(indexed))
        self.assertEqual(len(self.solves), 1)

    def test_witness_reuses_index_after_mode_is_restored(self):
        self.statuses = [0]
        origin = self.invoke(self.a)
        index = self.evidence_paths(origin)[0]
        original = index.read_bytes()
        before = index.stat()
        index.chmod(0o400)
        with self.assertRaisesRegex(ValueError, "invalid portable origin journal"):
            self.invoke(self.b, ["--reuse-only", *self.check])
        index.chmod(before.st_mode & 0o7777)
        after = index.stat()
        self.assertNotEqual(after.st_ctime_ns, before.st_ctime_ns)
        self.assertEqual((after.st_dev, after.st_ino, after.st_mtime_ns, after.st_mode),
                         (before.st_dev, before.st_ino, before.st_mtime_ns, before.st_mode))
        for root in (self.a, self.b):
            with self.subTest(checkout=root):
                found = self.invoke(root, ["--reuse-only", *self.check])
                self.assertEqual(found["mode"], "indexed")
                self.assertEqual(found["manifest"], origin["manifest"])
                self.assertIn("portable", found)
                self.revalidate(root, found)
        self.assertEqual(index.read_bytes(), original)
        self.assertEqual(len(self.solves), 1)

    def test_witness_reuses_index_after_simulated_remount(self):
        self.statuses = [0]
        origin = self.invoke(self.a)
        index = self.evidence_paths(origin)[0]
        original = index.read_bytes()
        identity = formal.toolhash.identity
        device, inode, *_ = identity(index.stat())

        def remounted(info):
            physical = identity(info)
            if physical[:2] == (device, inode):
                return (device + 1, inode + 1, *physical[2:])
            return physical

        with patch.object(formal.toolhash, "identity", side_effect=remounted):
            for root in (self.a, self.b):
                with self.subTest(checkout=root):
                    found = self.invoke(root, ["--reuse-only", *self.check])
                    self.assertEqual(found["mode"], "indexed")
                    self.assertEqual(found["manifest"], origin["manifest"])
                    self.assertIn("portable", found)
                    self.revalidate(root, found)
        self.assertEqual(index.read_bytes(), original)
        self.assertEqual(len(self.solves), 1)

    def test_witness_refuses_changed_index_bytes_mtime_or_manifest(self):
        self.statuses = [0]
        origin = self.invoke(self.a)
        index = self.evidence_paths(origin)[0]
        original = index.read_bytes()
        info = index.stat()
        changed = original.replace(b"\n", b" ", 1)
        self.assertNotEqual(changed, original)
        self.assertEqual(len(changed), len(original))
        index.write_bytes(changed)
        os.utime(index, ns=(info.st_atime_ns, info.st_mtime_ns))
        with self.assertRaisesRegex(ValueError, "invalid portable origin journal"):
            self.invoke(self.b, ["--reuse-only", *self.check])
        index.write_bytes(original)
        os.utime(index, ns=(info.st_atime_ns, info.st_mtime_ns - 2_000_000_000))
        with self.assertRaisesRegex(ValueError, "invalid portable origin journal"):
            self.invoke(self.b, ["--reuse-only", *self.check])
        formal_evidence.write(index, {"manifest": dict(origin["manifest"], sha256="0" * 64)}, replace=True)
        with self.assertRaisesRegex(ValueError, "invalid formal index"):
            self.invoke(self.b, ["--reuse-only", *self.check])
        self.assertEqual(len(self.solves), 1)

    def test_witness_refuses_wrong_manifest_or_malformed_origin_index_journal(self):
        self.statuses = [0]
        origin = self.invoke(self.a)
        indexed = self.invoke(self.b, ["--reuse-only", *self.check])
        journal = Path(origin["invocation"]["stdout"]["path"]).with_name("after.json")
        original = formal_evidence.read(journal)
        snapshot = original["index"]
        descriptor = snapshot["file"]
        identity = snapshot["identity"]
        changes = (
            {"manifest": dict(origin["manifest"], sha256="0" * 64)},
            {"extra": None},
            {"file": dict(descriptor, extra=None)},
            {"file": dict(descriptor, path=str(self.store / "other"))},
            {"file": dict(descriptor, length=descriptor["length"] + 1)},
            {"file": dict(descriptor, sha256="0" * 63)},
            {"identity": identity[1:]},
            {"identity": [True, *identity[1:]]},
        )
        cases = [dict(original, index=dict(snapshot, **change)) for change in changes]
        cases.append(dict(original, attempts=[origin["manifest"], origin["manifest"]]))
        for case, altered in enumerate(cases):
            with self.subTest(case=case):
                formal_evidence.write(journal, altered, replace=True)
                with self.assertRaisesRegex(ValueError, "invalid portable origin journal"):
                    self.invoke(self.b, ["--reuse-only", *self.check])
                with self.assertRaisesRegex(ValueError, "invalid portable origin journal"):
                    self.revalidate(self.b, indexed)
        formal_evidence.write(journal, original, replace=True)
        self.revalidate(self.b, indexed)
        self.assertEqual(len(self.solves), 1)

    def test_witness_refuses_same_bytes_index_replacement_within_run(self):
        self.statuses = [0]
        origin = self.invoke(self.a)
        index = self.evidence_paths(origin)[0]
        original = index.read_bytes()
        info = index.stat()

        def replace_index():
            formal_evidence.write(index, formal_evidence.read(index), replace=True)
            index.chmod(info.st_mode & 0o7777)
            os.utime(index, ns=(info.st_atime_ns, info.st_mtime_ns))
            self.assertEqual(index.read_bytes(), original)
            self.assertNotEqual(index.stat().st_ino, info.st_ino)

        self.after_child = replace_index
        with self.assertRaisesRegex(ValueError, "current formal index was replaced"):
            self.invoke(self.b, ["--reuse-only", *self.check])
        self.assertEqual(len(self.solves), 1)


if __name__ == "__main__":
    unittest.main()
