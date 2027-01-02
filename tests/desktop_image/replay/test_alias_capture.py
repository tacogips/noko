"""Exercise the ordered alias boundary with private files and fake children."""
from copy import deepcopy
from dataclasses import asdict
from hashlib import file_digest
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import check
import check_modes
import alias_capture
from alias_evidence import INIT, VARS
from derive_inventory import canonical, digest
from held import Archive
from inventory import MAX_BYTES, MODEL, Case, Entry, Input, Inventory, Rejected, TraceSet, VECTOR, _commands
from test_corpus_compare import wire


CHECKED, SPEED = check_modes.given(("none", "speed"))


class AliasCaptureTest(unittest.TestCase):
    WITNESS = "first_grant_clean"
    RAVEN = "2" * 40
    REVISION = "1" * 40

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.run = self.root / "run"
        self.mode_dir = self.run / "none"
        self.archive_path = self.root / "archive"
        self.history_root = self.root / "original"
        self.script = self.root / "alias-fixture.py"
        self.history = self.root / "imgalias3.json"
        self.profile = self.root / "profile.json"
        mutations = self.root / "mutations"
        for path in (self.run, self.archive_path, mutations):
            check.dispatch._mkdir(path)
        check.prepare_mode(self.run, "none", mutations, b"fixture")
        check.dispatch._mkdir(self.mode_dir / "snapshots")

    def write(self, path, raw):
        return check.dispatch._write(path, raw)

    def setup_plan(self, *, malformed=False, release=False):
        profile = {"version": 1, "revision": self.REVISION, "raven": self.RAVEN, "variables": VARS,
                   "versions": {"held": {"raven": "held", "quint": None, "evaluator": None},
                                "current": {"raven": "live", "quint": "fixture", "evaluator": "fixture"}},
                   "lanes": {}}
        rows = [deepcopy(INIT), {**deepcopy(INIT), "reply": "refused"}]
        rows_sha = digest(canonical(rows))
        metadata = {"format": "ITF", "status": "ok", "source": MODEL}
        doc = {"#meta": metadata, "vars": VARS,
               "states": [{**wire(row), "#meta": {"index": i}} for i, row in enumerate(rows)]}
        held_raw = canonical(doc)
        self.payloads = {}
        self.files = {}
        entries, producers, roster = {}, [], []
        for lane, physical in alias_capture.LANES:
            directed = lane == "directed"
            run_name = "example_run" if directed else None
            name = (run_name or "0") + ".itf.json"
            snapshot = self.mode_dir / "snapshots" / lane
            check.dispatch._mkdir(snapshot)
            check.dispatch._mkdir(self.archive_path / physical)
            self.write(self.archive_path / physical / name, held_raw)
            self.write(snapshot / name, held_raw)
            current_doc = deepcopy(doc)
            if malformed and not directed:
                current_doc["states"][1]["s"]["origInstall"]["#bigint"] = "3"
            live_raw = json.dumps(current_doc, indent=2).encode()
            self.payloads[f"image-{lane}"] = {name: live_raw}
            self.files[lane] = name
            entries[lane] = (Entry(Case(name, 2), digest(held_raw), rows_sha),)
            target = self.run / "current" / "products" / lane
            producer = f"image-{lane}"
            selector = ("--match", "_run$") if directed else ("--n-traces", "1", "--max-steps", "1", "--max-samples", "1")
            template = "{test}" if directed else "{seq}"
            producers.append(check.dispatch.Producer(
                producer, ("quint", "test" if directed else "run", MODEL, "--backend", "rust",
                           "--seed", "12345", *selector, "--out-itf", "{output}/" + template + ".itf.json"),
                TraceSet(tuple(VARS), ((run_name, 2),), 12345, MAX_BYTES),
                destination=lane))
            roster.extend(_commands(self.mode_dir / "desktop-image-replay", snapshot, f"held-{lane}", entries[lane], "none"))
            roster.extend(_commands(self.mode_dir / "desktop-image-replay", target, producer, entries[lane], "none"))
            profile["lanes"][lane] = {
                "metadata": metadata, "generated": {},
                "heldSample": {"path": str(self.archive_path / physical / name), "sha256": digest(held_raw)},
                "currentSample": {"path": str(target / name), "sha256": digest(live_raw)},
            }

        self.inventory = Inventory(entries["directed"], entries["random"])
        self.archive = Archive(self.archive_path, self.inventory)
        self.profile_body = profile
        modes = (CHECKED, SPEED) if release else ("none",)
        if release:
            patcher = patch.dict(os.environ, ODIN_CHECK_RELEASE="1")
            patcher.start()
            self.addCleanup(patcher.stop)
            speed = self.run / SPEED
            for path in (speed, speed / "snapshots", *(speed / "snapshots" / lane for lane in self.files)):
                check.dispatch._mkdir(path)
            for lane, name in self.files.items():
                relative = Path("snapshots") / lane / name
                self.write(speed / relative, (self.mode_dir / relative).read_bytes())
                roster.extend(_commands(speed / "desktop-image-replay", speed / "snapshots" / lane,
                                        f"held-{lane}", entries[lane], SPEED))
        self.plan = check.Plan(tuple(producers), tuple(roster), ())
        self.fake_runs = []

        def fake_run(argv, *, outputs, reason):
            label = outputs.name
            self.fake_runs.append(label)
            products = [self.write(outputs / name, raw) for name, raw in self.payloads[label].items()]
            option = argv.index("--out-itf") + 1
            recipe = argv[:]
            recipe[option] = "{traces}/" + Path(recipe[option]).name
            return {"inputs": {"argv": recipe}, "products": products}

        self.adapter = SimpleNamespace(__file__=__file__, run=fake_run, revalidate=lambda receipt: None)
        for target, name, value in (
            (check, "check_plan", modes),
            (check, "read_checkout", ((), b"fixture")),
            (check.dispatch, "_origin", self.adapter),
            (check.dispatch, "_formal_files", []),
            (alias_capture, "expected_inventory", self.inventory),
        ):
            patcher = patch.object(target, name, return_value=value)
            patcher.start()
            self.addCleanup(patcher.stop)
        for name, value in (("SCRIPT", self.script), ("TOTALS", {"directed": (1, 2), "random": (1, 2)}),
                            ("REQUIRED", {self.WITNESS: "synthetic witness"})):
            patcher = patch.object(alias_capture, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.owner = check.OrderedDispatch(self.run, revision=self.REVISION, inputs=(VECTOR,), plan=self.plan,
                                           review={}, mutations_root=self.root / "mutations")

    def produce(self):
        self.owner.produce("image-directed")
        self.owner.produce("image-random")

    def report(self, root, *, live=False):
        report = {"scope": "synthetic", "limitations": [], "corpora": {}, "errors": [],
                  "counts": {self.WITNESS: 2}, "gaps": []}
        for lane, physical in alias_capture.LANES:
            entry, = getattr(self.inventory, lane)
            name = entry.case.name
            sha = digest(self.payloads[f"image-{lane}"][name]) if live else entry.file_sha256
            file = {"rows": 2, "fileSha256": sha, "rowsSha256": entry.rows_sha256}
            witness = {"file": name, "predecessorIndex": 0, "successorIndex": 1, "predecessor": INIT,
                       "successor": {**INIT, "reply": "refused"},
                       "expectedSuccessor": {**INIT, "reply": "refused"}, "predicates": {"edge": True}}
            corpus = {"directory": str(root / physical), "traceCount": 1, "validatedTraces": 1,
                      "rows": 2, "edges": 1, "files": {name: file}, "gaps": [],
                      "counts": {self.WITNESS: 1}, "witnesses": {self.WITNESS: witness}}
            for key in ("fileSha256", "rowsSha256"):
                corpus[key] = digest(canonical({name: file[key]}))
            report["corpora"][physical] = corpus
        return report

    def arguments(self, *, change_live=None, action="", status=0, stderr="", duplicate=False):
        history = canonical(self.report(self.history_root))
        self.write(self.history, history)
        patcher = patch.dict(alias_capture.PINS, {"imgalias3.json": digest(history)})
        patcher.start()
        self.addCleanup(patcher.stop)
        view = self.mode_dir / "aliases" / "current-view"
        outputs = {str(self.archive_path / "directed"): self.report(self.archive_path),
                   str(view / "directed"): self.report(view, live=True)}
        if change_live:
            change_live(outputs[str(view / "directed")])
        single_key, repeated_key = '"errors": [],', '"errors": [], "errors": [],'
        script = (
            "from pathlib import Path\nimport json\nimport sys\n"
            "assert sys.argv[1] == '--root' and sys.argv[3:] == ['--sim']\n"
            "root = Path(sys.argv[2])\nassert set(p.name for p in root.parent.iterdir()) == {'directed', 'sim'}\n"
            f"reports = json.loads({json.dumps(outputs)!r})\n"
            f"{action}\n"
            "text = json.dumps(reports[str(root)], indent=2, sort_keys=True)\n"
            f"if {duplicate!r}: text = text.replace({single_key!r}, {repeated_key!r})\n"
            f"print(text)\nprint({stderr!r}, file=sys.stderr, end='')\nsys.exit({status})\n"
        ).encode()
        self.write(self.script, script)
        raw = canonical(self.profile_body)
        self.write(self.profile, raw)
        interpreter = Path(sys.executable).resolve()
        return dict(archive=self.archive, profile=Input(self.profile, digest(raw)), raven=self.RAVEN,
                    sources={"directed": MODEL, "random": MODEL}, historical=Input(self.history, digest(history)),
                    historical_root=self.history_root, interpreter=Input(interpreter, digest(interpreter.read_bytes())),
                    script=Input(self.script, digest(script)))

    def test_aliases_follow_real_dispatch_record_and_bind_both_views(self):
        self.setup_plan()
        self.produce()
        descriptor = self.owner.capture_aliases(**self.arguments())
        self.assertEqual(self.fake_runs, ["image-directed", "image-random"])
        root = self.mode_dir / "aliases"
        evidence = json.loads(Path(descriptor["path"]).read_bytes())
        phases = [json.loads(path.read_bytes())["phase"] for path in sorted(self.owner._journal.iterdir())]
        self.assertEqual(phases, ["producers", "producers", "aliases"])
        for generation, operand in (("held", self.archive_path), ("current", root / "current-view")):
            record = evidence["runs"][generation]
            self.assertEqual(record["argv"][1:], ["-B", str(self.script), "--root", str(operand / "directed"), "--sim"])
            self.assertEqual(record["script"]["sha256"], digest(self.script.read_bytes()))
            self.assertEqual(record["exit"], 0)
            self.assertEqual(record["stderr"]["length"], 0)
            self.assertEqual(record["report"], record["stdout"])
            self.assertEqual(record["report"]["sha256"], digest((root / generation / "stdout").read_bytes()))
        for lane, physical in alias_capture.LANES:
            name = self.files[lane]
            copy = root / "current-view" / physical / name
            product = self.run / "current" / "products" / lane / name
            self.assertEqual(copy.read_bytes(), product.read_bytes())
            self.assertNotEqual(copy.stat().st_ino, product.stat().st_ino)
            self.assertEqual(copy.stat().st_mode & 0o777, 0o600)
        alias_capture.revalidate(descriptor)
        (root / "current" / "stderr").write_bytes(b"late drift")
        with self.assertRaisesRegex(Rejected, "evidence changed"):
            alias_capture.revalidate(descriptor)

    def release_boundary(self):
        self.setup_plan(release=True)
        self.produce()
        self.owner.capture_aliases(**self.arguments())

        def invoke(owner, label):
            owner._done["commands"][label] = {"label": label}

        runner = patch.object(check.dispatch.Dispatch, "invoke", autospec=True, side_effect=invoke)
        verifier = patch.object(check.OrderedDispatch, "_check_invocation")
        child = runner.start()
        self.addCleanup(runner.stop)
        verifier.start()
        self.addCleanup(verifier.stop)
        for command in self.plan.commands:
            if command.mode == "none":
                self.owner.invoke(command.label)
        child.reset_mock()
        return child

    def test_release_replay_requires_its_own_comparison_after_aliases(self):
        child = self.release_boundary()
        with self.assertRaisesRegex(Rejected, "unexpected ordered dispatch"):
            self.owner.invoke(f"{SPEED}-held-directed-0")
        child.assert_not_called()
        with self.assertRaisesRegex(Rejected, "incomplete ordered dispatch"):
            self.owner.finish()

    def test_release_comparison_binds_its_snapshot_before_replay(self):
        child = self.release_boundary()
        descriptor = self.owner.compare_mode(SPEED)
        report = json.loads(Path(descriptor["path"]).read_bytes())
        self.assertIs(report["equal"], True)
        self.assertEqual(report["mode"], SPEED)
        self.assertEqual(report["files"][0]["held"]["path"],
                         str(self.run / SPEED / "snapshots/directed" / self.files["directed"]))
        self.assertEqual(report["files"][0]["current"]["path"],
                         str(self.run / "current/products/directed" / self.files["directed"]))
        ordinal = len(self.owner._entries) - 1
        entry = json.loads((self.owner._journal / f"{ordinal}.json").read_bytes())
        self.assertEqual(entry, {"ordinal": ordinal, "phase": "comparison", "record": descriptor})
        self.owner.invoke(f"{SPEED}-held-directed-0")
        child.assert_called_once_with(self.owner, f"{SPEED}-held-directed-0")
        self.assertEqual(self.fake_runs, ["image-directed", "image-random"])

    def test_release_snapshot_drift_blocks_replay_even_after_a_good_default_comparison(self):
        child = self.release_boundary()
        snapshot = self.run / SPEED / "snapshots/random" / self.files["random"]
        snapshot.write_bytes(b"wrong bytes")
        with self.assertRaises(Rejected):
            self.owner.compare_mode(SPEED)
        with self.assertRaisesRegex(Rejected, "unexpected ordered dispatch"):
            self.owner.invoke(f"{SPEED}-held-directed-0")
        child.assert_not_called()
        report = json.loads((self.run / SPEED / "corpus-comparison.json").read_bytes())
        self.assertIs(report["equal"], False)
        self.assertEqual(report["file"], self.files["random"])

    def test_large_pinned_interpreter_uses_physical_argv_and_revalidates(self):
        self.setup_plan()
        self.produce()
        interpreter = self.root / "physical Python"
        with interpreter.open("wb") as stream:
            stream.seek(17_593_391)
            stream.write(b"x")
        interpreter.chmod(0o700)
        caller = self.root / "python"
        caller.symlink_to(interpreter)
        with caller.open("rb") as stream:
            pin = file_digest(stream, "sha256").hexdigest()
        args = dict(self.arguments(), interpreter=Input(caller.resolve(strict=True), pin))

        def foreground(command, folder, _records):
            self.assertEqual(command.argv[0], str(interpreter))
            root = Path(command.argv[4]).parent
            report = self.report(root, live=folder.name == "current")
            check.dispatch._mkdir(folder)
            stdout = (json.dumps(report, indent=2, sort_keys=True) + "\n").encode()
            outcome = {"command": check.evidence_value(asdict(command)), "state": "exited",
                       "exit": 0, "complete": True, "stderr": self.write(folder / "stderr", b""),
                       "stdout": self.write(folder / "stdout", stdout)}
            self.write(folder / "outcome.json", canonical(outcome))
            return outcome

        with patch.object(check, "foreground", side_effect=foreground) as child:
            descriptor = self.owner.capture_aliases(**args)
            self.assertEqual(child.call_count, 2)
        evidence = json.loads(Path(descriptor["path"]).read_bytes())
        mark = evidence["interpreter"]
        self.assertEqual((mark["path"], mark["length"], mark["sha256"]), (str(interpreter), 17_593_392, pin))
        alias_capture.revalidate(descriptor)
        replacement = interpreter.with_suffix(".replacement")
        replacement.write_bytes(interpreter.read_bytes())
        replacement.chmod(0o700)
        replacement.replace(interpreter)
        with self.assertRaisesRegex(Rejected, "interpreter identity changed"):
            alias_capture.revalidate(descriptor)

    def test_interpreter_replacement_during_failed_launch_refuses(self):
        self.setup_plan()
        self.produce()
        interpreter = self.root / "python"
        raw = b"fixture executable"
        interpreter.write_bytes(raw)
        interpreter.chmod(0o700)

        def replace_during_launch(command, _folder, _records):
            self.assertEqual(command.argv[0], str(interpreter))
            replacement = interpreter.with_suffix(".replacement")
            replacement.write_bytes(raw)
            replacement.chmod(0o700)
            replacement.replace(interpreter)
            raise Rejected("synthetic child failure")

        args = dict(self.arguments(), interpreter=Input(interpreter, digest(raw)))
        with patch.object(check, "foreground", side_effect=replace_during_launch) as child:
            with self.assertRaisesRegex(Rejected, "interpreter identity changed"):
                self.owner.capture_aliases(**args)
            child.assert_called_once()
        self.assertFalse((self.mode_dir / "aliases" / "alias-evidence.json").exists())

    def test_hardlinked_interpreter_refuses_even_with_exact_digest(self):
        self.setup_plan()
        self.produce()
        interpreter = self.root / "python"
        raw = b"fixture executable"
        interpreter.write_bytes(raw)
        interpreter.chmod(0o700)
        (self.root / "second-link").hardlink_to(interpreter)
        args = dict(self.arguments(), interpreter=Input(interpreter, digest(raw)))
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "invalid single-link interpreter executable"):
                self.owner.capture_aliases(**args)
            child.assert_not_called()

    def test_wrong_interpreter_digest_refuses_before_either_child(self):
        self.setup_plan()
        self.produce()
        args = self.arguments()
        args["interpreter"] = Input(args["interpreter"].path, "a" * 64)
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "pinned interpreter changed"):
                self.owner.capture_aliases(**args)
            child.assert_not_called()

    def test_interpreter_pin_requires_the_physical_path(self):
        self.setup_plan()
        self.produce()
        args = self.arguments()
        physical = args["interpreter"]
        caller = self.root / "python"
        caller.symlink_to(physical.path)
        args["interpreter"] = Input(caller, physical.sha256)
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "expected a canonical absolute operand"):
                self.owner.capture_aliases(**args)
            child.assert_not_called()

    def test_aliases_refuse_before_both_producers(self):
        self.setup_plan()
        self.owner.produce("image-directed")
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "unexpected ordered dispatch"):
                self.owner.capture_aliases(**self.arguments())
            child.assert_not_called()

    def test_first_replay_refuses_without_aliases(self):
        self.setup_plan()
        self.produce()
        with patch.object(check.dispatch.Dispatch, "invoke") as child:
            with self.assertRaisesRegex(Rejected, "unexpected ordered dispatch"):
                self.owner.invoke(self.plan.commands[0].label)
            child.assert_not_called()

    def test_short_corpus_refuses_before_either_child(self):
        self.setup_plan()
        self.produce()
        with (patch.dict(alias_capture.TOTALS, directed=(107, 3620)),
              patch.object(check, "foreground") as child):
            with self.assertRaisesRegex(Rejected, "inventory totals"):
                self.owner.capture_aliases(**self.arguments())
            child.assert_not_called()

    def test_changed_inventory_pin_refuses_before_either_child(self):
        self.setup_plan()
        self.produce()
        entry, = self.inventory.random
        different = Inventory(self.inventory.directed, (Entry(entry.case, "a" * 64, entry.rows_sha256),))
        with (patch.object(alias_capture, "expected_inventory", return_value=different),
              patch.object(check, "foreground") as child):
            with self.assertRaisesRegex(Rejected, "frozen alias inventory"):
                self.owner.capture_aliases(**self.arguments())
            child.assert_not_called()

    def test_profile_must_bind_owner_revision(self):
        self.setup_plan()
        self.produce()
        self.profile_body["revision"] = "3" * 40
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "profile.revision"):
                self.owner.capture_aliases(**self.arguments())
            child.assert_not_called()

    def test_profile_must_bind_owner_raven(self):
        self.setup_plan()
        self.produce()
        args = dict(self.arguments(), raven="3" * 40)
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "profile.raven"):
                self.owner.capture_aliases(**args)
            child.assert_not_called()

    def test_profile_must_bind_diagnostic_sources(self):
        self.setup_plan()
        self.produce()
        args = dict(self.arguments(), sources={"directed": MODEL + "::{test}", "random": MODEL})
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "diagnostic source"):
                self.owner.capture_aliases(**args)
            child.assert_not_called()

    def test_misbound_profile_sample_refuses_before_either_child(self):
        self.setup_plan()
        self.produce()
        sample = self.profile_body["lanes"]["random"]["currentSample"]
        sample["sha256"] = "a" * 64
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "sample differs"):
                self.owner.capture_aliases(**self.arguments())
            child.assert_not_called()

    def test_malformed_compared_file_saves_seed_and_original_paths(self):
        self.setup_plan(malformed=True)
        self.produce()
        with patch.object(check, "foreground") as child:
            with self.assertRaisesRegex(Rejected, "origInstall"):
                self.owner.capture_aliases(**self.arguments())
            child.assert_not_called()
        record = json.loads((self.mode_dir / "corpus-comparison.json").read_bytes())
        self.assertIs(record["equal"], False)
        self.assertEqual(record["seed"], 12345)
        self.assertEqual(record["heldOriginal"], str(self.archive_path / "sim" / "0.itf.json"))
        self.assertEqual(record["currentOriginal"], str(self.run / "current/restore/image-random/0.itf.json"))
        self.assertEqual(record["failure"], "random/0.itf.json: current: states[1].s.origInstall")

    def test_comparison_readback_refuses_forged_product_with_fresh_report_digest(self):
        self.setup_plan()
        self.produce()
        compare = alias_capture.compare_corpora

        def forge(*args, **kwargs):
            saved = compare(*args, **kwargs)
            report = json.loads(saved.path.read_bytes())
            report["files"][1]["current"]["sha256"] = report["files"][1]["held"]["sha256"]
            raw = canonical(report)
            saved.path.write_bytes(raw)
            return Input(saved.path, digest(raw))

        with (patch.object(alias_capture, "compare_corpora", side_effect=forge),
              patch.object(check, "foreground") as child):
            with self.assertRaisesRegex(Rejected, r"comparison readback differs at random/0\.itf\.json"):
                self.owner.capture_aliases(**self.arguments())
            child.assert_not_called()

    def test_current_witness_payload_must_agree_exactly(self):
        self.setup_plan()
        self.produce()

        def change(report):
            report["corpora"]["sim"]["witnesses"][self.WITNESS]["predicates"]["edge"] = 1

        with self.assertRaisesRegex(Rejected, "current alias payload differs"):
            self.owner.capture_aliases(**self.arguments(change_live=change))
        self.assertFalse((self.mode_dir / "aliases" / "alias-evidence.json").exists())

    def test_report_cannot_swap_a_current_file_digest_for_the_held_pin(self):
        self.setup_plan()
        self.produce()

        def change(report):
            entry, = self.inventory.random
            report["corpora"]["sim"]["files"][entry.case.name]["fileSha256"] = entry.file_sha256

        with self.assertRaisesRegex(Rejected, r"alias sim\.files differs from the bound corpus"):
            self.owner.capture_aliases(**self.arguments(change_live=change))

    def test_duplicate_report_key_stops_before_current_child(self):
        self.setup_plan()
        self.produce()
        with self.assertRaisesRegex(Rejected, "duplicate JSON key"):
            self.owner.capture_aliases(**self.arguments(duplicate=True))
        self.assertFalse((self.mode_dir / "aliases" / "current").exists())

    def test_child_failure_retains_both_streams_and_exit(self):
        self.setup_plan()
        self.produce()
        with self.assertRaisesRegex(Rejected, r"unexpected child result \(exited, 2\)"):
            self.owner.capture_aliases(**self.arguments(status=2, stderr="failure\n"))
        logs = self.mode_dir / "aliases" / "held"
        outcome = json.loads((logs / "outcome.json").read_bytes())
        self.assertEqual(outcome["exit"], 2)
        self.assertTrue(outcome["complete"])
        self.assertEqual(outcome["stderr"]["sha256"], digest(b"failure\n"))
        self.assertEqual(outcome["stdout"]["sha256"], digest((logs / "stdout").read_bytes()))

    def test_same_byte_replacement_in_current_view_refuses(self):
        self.setup_plan()
        self.produce()
        path = self.mode_dir / "aliases/current-view/sim/0.itf.json"
        action = (f"p = Path({str(path)!r})\n"
                  "replacement = p.with_suffix('.replacement')\n"
                  "replacement.write_bytes(p.read_bytes())\nreplacement.chmod(0o600)\nreplacement.replace(p)")
        with self.assertRaisesRegex(Rejected, "evidence identity changed"):
            self.owner.capture_aliases(**self.arguments(action=action))
        self.assertFalse((self.mode_dir / "aliases" / "current").exists())
