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


if __name__ == "__main__":
    unittest.main()
