"""Deterministic controls for the production prior reader, with no formal tools."""

from copy import deepcopy
from dataclasses import replace
import importlib.util
import io
import os
from pathlib import Path
import re
import tempfile
import unittest
from unittest.mock import patch

import browser_prior as prior
from browser_prior import evidence, formal, origin


ROOT = formal.ROOT


class BrowserPriorTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.checkout = root / "checkout"
        self.checkout.mkdir()
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.checkout)
        self.slots = root / "slots"
        self.history = self.slots / "formal-search"
        self.folder = self.slots / "evidence"
        self.installed = self.folder / "installed-tools-v1"
        self.run_dir = root / "run"
        self.work = self.run_dir / "web.fixture"
        for path in (self.slots, self.history, self.folder, self.installed, self.run_dir, self.work):
            path.mkdir(mode=0o700)
        self.git_dir = root / "git-metadata"
        self.git_dir.mkdir()
        self.revision = prior.RAVEN_REVISION
        tools = root / "tools"
        tools.mkdir()
        evaluator = tools / "evaluator"
        veil = tools / "veil"
        evaluator.mkdir()
        veil.mkdir()
        self.enterContext(patch.dict(os.environ, {
            "NOKO_BROWSER_REUSE_SECONDS": "179", "RAVEN_RUN_DIR": str(self.run_dir),
            "NOKO_CHECK_SLOTS": str(self.slots), "PATH": str(tools),
            "QUINT_HOME": str(evaluator), "RAVEN_VEIL_HOME": str(veil),
            "XDG_CONFIG_HOME": str(root / "config"), "XDG_CACHE_HOME": str(root / "cache"),
        }, clear=True))
        self.enterContext(patch.object(formal, "ROOT", self.checkout))
        self.enterContext(patch.object(formal, "git", side_effect=self.fixture_git))
        self.enterContext(patch.object(formal.subprocess, "Popen", side_effect=AssertionError("launched a process")))
        self.raven_link = (self.checkout / prior.RAVEN).parent
        self.raven = tools / "raven"
        self.raven.write_bytes(b"fixture")
        self.raven_link.symlink_to(tools)
        self.enterContext(patch.object(prior, "RAVEN_HASH", evidence.digest(self.raven)))
        quint = tools / "quint"
        quint.write_bytes(b"fixture")
        quint.chmod(0o700)
        for name in (*prior.SOURCE_HASHES, prior.SIBLING):
            model = self.checkout / name
            model.parent.mkdir(parents=True, exist_ok=True)
            model.write_bytes((ROOT / name).read_bytes())

        # Install manifests for the two empty tool inputs in the fake store.
        reference = formal.toolhash.manifest(self.installed, dict(
            version=formal.toolhash.VERSION, kind="quint-evaluator", view="evaluators", files={}, links={},
        ))
        self.manifest_file = self.installed / f"manifest-{reference['sha256']}.json"
        formal.toolhash.manifest(self.installed, dict(
            version=formal.toolhash.VERSION, kind="veil", view="search", files={}, links={},
            root=str(veil), resolved=str(veil),
        ))

    def fixture_git(self, directory, *args):
        self.assertEqual(directory, self.checkout)
        if args == ("rev-parse", "--absolute-git-dir"):
            return str(self.git_dir)
        self.assertEqual(args, ("rev-parse", "HEAD:vendor/raven"))
        return self.revision

    def prepare(self, name, *, exact=False, publish=True):
        reviewed = next(command for command in prior.COMMANDS if command.name == name)
        self.destination = self.work / reviewed.directory if reviewed.directory else None
        if self.destination is not None:
            self.destination.mkdir(mode=0o700)
        self.tail = reviewed.tail(self.work)
        req = origin.request(self.tail, self.destination, None)
        _, inputs = prior.read_only_fingerprint(req, self.folder)
        previous = deepcopy(inputs)
        del previous["files"][prior.SIBLING]
        if name in ("quint-check", "browser-check"):
            previous["executable"]["resolved"] = prior.RAVEN
        if reviewed.seconds == 180:
            previous["tools"]["raven"]["resolved"] = prior.RAVEN
        self.inputs = inputs
        self.command = replace(reviewed, current=evidence.key(inputs), predecessor=evidence.key(previous))
        self.enterContext(patch.object(prior, "COMMANDS", (self.command,)))
        self.scan = self.enterContext(patch.object(prior, "read_only_fingerprint",
                                                  wraps=prior.read_only_fingerprint))
        self.req = req
        self.chosen_inputs = inputs if exact else previous
        key = evidence.key(self.chosen_inputs)
        self.attempt = self.folder / f"{key[:12]}.fixture"
        self.attempt.mkdir(mode=0o700)
        self.index = self.folder / f"{key}.json"
        self.lock = self.index.with_suffix(".lock")
        self.current = self.folder / f"{self.command.current}.json"
        self.lock.touch()
        self.log = self.attempt / "output.log"
        verdict = {
            "verify-browser-safe": "holds safe: veil, 2556 states",
            "refute-browser-ticketSafe": "violated ticketSafe: simulator, 9 states, seed 42",
            "refute-browser-blockedSafe": "violated blockedSafe: veil, 8 states",
        }.get(name, "fixture pass")
        self.log.write_text(verdict + "\n")
        argv = req.attempt_argv(self.attempt)
        products = []
        if self.destination is not None:
            if req.command[1] == "test":
                names = re.findall(r"(?m)^  run (\w+_run) =", req.source.read_text())
            else:
                names = map(str, range(1000))
            for label in names:
                (self.attempt / f"{label}.itf.json").write_text('{"states":[{}]}')
            products = formal.trace_products(self.attempt, req.target, argv)
        self.row = dict(
            key=key, inputs=self.chosen_inputs, result="passed", exit=0, processExit=0, argv=argv,
            retry=False, cleanup="complete", started=1, finished=2, reason="",
            streams={"stdout": evidence.describe(self.log)}, products=products,
        )
        self.history_path = self.history / f"search-{req.search}.json" if req.search else None
        if self.history_path:
            self.history_path.with_suffix(".lock").touch()
        self.write_attempt(publish=publish)

    def write_attempt(self, *, publish=True):
        path = self.attempt / "result.json"
        evidence.write(path, self.row, replace=path.exists())
        if publish:
            evidence.write(self.index, {"manifest": evidence.describe(path)}, replace=self.index.exists())
        if self.history_path:
            evidence.write(self.history_path, dict(
                state="complete", retry=False, retryUsed=False, log=str(self.log), started=1,
                streams=self.row["streams"], exit=0, finished=2,
            ), replace=self.history_path.exists())

    def admit(self):
        return prior.admit(self.work, self.tail)

    def refuse(self, message):
        with self.assertRaisesRegex((ValueError, OSError), message):
            with self.admit():
                self.fail("admitted invalid evidence")
        if self.destination is not None:
            self.assertEqual(list(self.destination.iterdir()), [])
        self.assertFalse(list(self.work.glob("*.prior.json")))

    def store_snapshot(self):
        return [(str(path), path.lstat().st_ino, path.lstat().st_mtime_ns,
                 path.read_bytes() if path.is_file() else None)
                for path in sorted(self.slots.rglob("*"))]

    def test_exact_preferred_and_transcript_forwarded(self):
        self.prepare("browser-check", exact=True)
        predecessor = self.folder / f"{self.command.predecessor}.json"
        predecessor.write_text("ignored invalid predecessor")
        before = self.store_snapshot()
        output = io.TextIOWrapper(io.BytesIO(), encoding="utf-8")
        with patch.object(formal.sys, "stdout", output), patch.object(formal.sys, "stderr", io.StringIO()):
            self.assertEqual(prior.main([str(self.work), *self.tail]), 0)
        self.assertEqual(output.buffer.getvalue(), self.log.read_bytes())
        receipt = evidence.read(self.work / "browser-check.prior.json")
        self.assertEqual((receipt["mode"], receipt["admittedKey"], receipt["removed"]),
                         ("exact", self.command.current, None))
        self.assertEqual(before, self.store_snapshot())

    def test_prior_trace_identity_and_read_only_store(self):
        self.prepare("browser-simulation")
        before = self.store_snapshot()
        with self.admit() as (_, receipt, _):
            self.assertEqual(receipt["mode"], "predecessor")
            self.assertEqual(receipt["currentKey"], self.command.current)
            self.assertEqual(receipt["admittedKey"], self.command.predecessor)
            self.assertEqual(len(receipt["restoredProducts"]), 1000)
            for old, new in zip(receipt["originalProducts"], receipt["restoredProducts"], strict=True):
                self.assertEqual(Path(old["path"]).read_bytes(), Path(new["path"]).read_bytes())
                self.assertEqual(old["sha256"], new["sha256"])
        self.assertEqual(before, self.store_snapshot())
        self.assertFalse(self.current.with_suffix(".lock").exists())
        self.assertFalse(self.current.exists())

    def test_prior_search_keeps_tool_placement_and_history(self):
        self.prepare("verify-browser-safe")
        before = self.store_snapshot()
        with self.admit() as (_, receipt, _):
            self.assertEqual(receipt["seconds"], 179)
            self.assertIsNone(receipt["ravenPlacement"])
            self.assertEqual(receipt["historyIdentity"], self.req.search)
            self.assertEqual(receipt["history"]["manifest"], receipt["manifest"])
        self.assertEqual(before, self.store_snapshot())

    def test_prior_check_rewrites_both_raven_paths(self):
        self.prepare("quint-check")
        with self.admit() as (_, receipt, row):
            self.assertEqual(receipt["seconds"], 180)
            self.assertEqual(receipt["ravenPlacement"], {"current": str(self.raven), "prior": prior.RAVEN})
            self.assertEqual(row["inputs"]["executable"]["resolved"], prior.RAVEN)
            self.assertEqual(row["inputs"]["tools"]["raven"]["resolved"], prior.RAVEN)
            self.assertEqual(row["argv"][0], str(self.checkout / prior.RAVEN))

    def test_same_raven_bytes_at_another_path_do_not_match_the_current_key(self):
        self.prepare("browser-check", exact=True)
        other = self.raven.parent.with_name("other-tools")
        other.mkdir()
        (other / "raven").write_bytes(self.raven.read_bytes())
        self.raven_link.unlink()
        self.raven_link.symlink_to(other)
        with patch.object(origin, "index_snapshot", wraps=origin.index_snapshot) as snapshot:
            self.refuse("unreviewed current fingerprint")
            snapshot.assert_not_called()

    def test_raven_placement_bytes_revision_and_preview_are_checked(self):
        self.prepare("browser-check")
        preview = self.git_dir / "noko-formal.json"
        preview.symlink_to(self.git_dir / "missing")
        self.refuse("forbids Raven previews")
        preview.unlink()
        self.revision = "unreviewed"
        self.refuse("Raven revision changed")
        self.revision = prior.RAVEN_REVISION
        original = self.raven.read_bytes()
        self.raven.write_bytes(b"changed Raven")
        self.refuse("Raven binary or placement changed")
        self.raven.unlink()
        self.raven.mkdir()
        self.refuse("Raven binary or placement changed")
        self.raven_link.unlink()
        self.raven_link.mkdir()
        (self.raven_link / "raven").write_bytes(original)
        self.refuse("build directory must be a symlink")
        inside = self.checkout / "tools"
        self.raven_link.rename(inside)
        self.raven_link.symlink_to(inside)
        self.refuse("Raven binary or placement changed")
        self.scan.assert_not_called()

    def test_raven_retargeted_during_restore_removes_restored_traces(self):
        self.prepare("quint-runs")
        other = self.raven.parent.with_name("other-tools")
        other.mkdir()
        (other / "raven").write_bytes(self.raven.read_bytes())
        original_restore = prior.restore_from_index

        def restore_and_retarget(*args):
            original_restore(*args)
            self.raven_link.unlink()
            self.raven_link.symlink_to(other)

        before = self.store_snapshot()
        with patch.object(prior, "restore_from_index", side_effect=restore_and_retarget) as restore:
            self.refuse("unreviewed current fingerprint")
            restore.assert_called_once()
        self.assertEqual(before, self.store_snapshot())

    def test_miss_does_not_launch_or_write(self):
        self.prepare("quint-check", publish=False)
        before = self.store_snapshot()
        self.refuse("no indexed pass")
        self.assertEqual(before, self.store_snapshot())

    def test_corrupt_current_stops_before_predecessor(self):
        self.prepare("verify-browser-safe")
        self.current.write_text('{"manifest":null,"manifest":null}')
        self.current.with_suffix(".lock").touch()
        before = self.store_snapshot()
        with patch.object(origin, "index_snapshot", wraps=origin.index_snapshot) as snapshot:
            self.refuse("duplicate JSON key")
            snapshot.assert_called_once_with(self.folder, self.command.current)
        self.assertEqual(before, self.store_snapshot())

    def test_dangling_current_is_not_absent(self):
        self.prepare("quint-check")
        self.current.symlink_to(self.folder / "missing")
        self.current.with_suffix(".lock").touch()
        self.refuse("expected private regular")

    def test_invalid_search_history_and_verdict(self):
        self.prepare("verify-browser-safe")
        history = evidence.read(self.history_path)
        for changes, message in (
            ({"state": "running"}, "history disagrees"),
            ({"exit": 124}, "history disagrees"),
            ({"exit": 3}, "history disagrees"),
            ({"exit": -9}, "history disagrees"),
            ({"retryUsed": True}, "consumed retry"),
            ({"log": str(self.log.with_name("other.log"))}, "missing matching"),
        ):
            with self.subTest(changes=changes):
                evidence.write(self.history_path, dict(history, **changes), replace=True)
                self.refuse(message)
        self.history_path.unlink()
        self.refuse("missing matching")
        for verdict, message in (("holds safe: veil, 2555 states", "2556"),
                                 ("violated safe: veil, 2556 states", "verdict does not match")):
            self.log.write_text(verdict + "\n")
            self.row["streams"]["stdout"] = evidence.describe(self.log)
            self.write_attempt()
            self.refuse(message)
        self.log.write_text("holds safe: veil, 2556 states\n")
        self.row["streams"]["stdout"] = evidence.describe(self.log)
        self.row["retry"] = True
        self.write_attempt()
        self.refuse("retried attempt")

    def test_bad_attempt_and_manifest_are_refused_before_restore(self):
        self.prepare("quint-runs")
        original = deepcopy(self.row)
        for changes, message in (
            ({"exit": False}, "required verdict"),
            ({"processExit": False}, "required verdict"),
            ({"processExit": 1}, "required verdict"),
            ({"cleanup": "interrupted"}, "required verdict"),
            ({"retry": True}, "retried attempt"),
            ({"argv": [*self.row["argv"], "--unexpected"]}, "required verdict"),
            ({"result": "unexpected verdict"}, "required verdict"),
        ):
            with self.subTest(changes=changes):
                self.row = dict(deepcopy(original), **changes)
                self.write_attempt()
                with patch.object(prior, "restore_from_index") as restore:
                    self.refuse(message)
                    restore.assert_not_called()
        self.row = original
        self.write_attempt()
        self.manifest_file.write_bytes(b'{"changed":true}')
        self.refuse("damaged installed-tool manifest")

    def test_damaged_stream_and_products_are_refused_before_restore(self):
        self.prepare("browser-runs")
        first = Path(self.row["products"][0]["path"])
        original_log, original_trace = self.log.read_bytes(), first.read_bytes()
        with patch.object(prior, "restore_from_index") as restore:
            self.log.write_text("tampered log")
            self.refuse("stream set or bytes differ")
            self.log.write_bytes(original_log)
            first.write_bytes(b"tampered trace")
            self.refuse("trace products differ")
            first.write_bytes(original_trace)
            extra = self.attempt / "extra_run.itf.json"
            extra.write_bytes(original_trace)
            self.row["products"] = formal.trace_products(self.attempt, self.req.target, self.row["argv"])
            self.write_attempt()
            self.refuse("ITF names differ")
            extra.unlink()
            self.row["products"] = formal.trace_products(self.attempt, self.req.target, self.row["argv"])
            self.write_attempt()
            first.unlink()
            first.symlink_to(self.log)
            self.refuse("expected private regular")
            restore.assert_not_called()

    def test_input_and_lock_drift_remove_restored_traces(self):
        self.prepare("quint-runs")
        changed = dict(self.inputs, env={"QUINT_CHANGED": "1"})
        self.scan.side_effect = [(self.command.current, self.inputs), (evidence.key(changed), changed)]
        self.refuse("unreviewed current fingerprint")
        self.scan.side_effect = None
        original_restore = prior.restore_from_index

        def restore_and_replace_lock(*args):
            original_restore(*args)
            self.lock.rename(self.attempt / "old.lock")
            self.lock.touch()

        with patch.object(prior, "restore_from_index", side_effect=restore_and_replace_lock):
            self.refuse("lock was replaced")

    def test_new_current_index_during_restore_removes_traces(self):
        self.prepare("quint-runs")
        original_restore = prior.restore_from_index

        def restore_and_publish(*args):
            original_restore(*args)
            self.current.write_bytes(self.index.read_bytes())

        with patch.object(prior, "restore_from_index", side_effect=restore_and_publish):
            self.refuse("formal index changed")

    def test_profile_only_accepts_exact_argv(self):
        self.prepare("refute-browser-ticketSafe")
        original = self.tail
        for tail in (["--always-run", *original], ["--input", prior.SIBLING, *original],
                     [*original[:-1], "step"], [original[0], "180", *original[2:]]):
            self.tail = tail
            self.refuse("outside the nine")
        self.tail = original
        for name, value in (("NOKO_BROWSER_REUSE_SECONDS", "180"), ("CI", "true"), ("GITHUB_ACTIONS", "1"),
                            ("ODIN_CHECK_RELEASE", "1"), ("ODIN_CHECK_RELEASE", "0"),
                            ("RAVEN_VERIFY_FRESH", "1"), ("RAVEN_VERIFY_FRESH", "invalid"),
                            ("RAVEN_OUTPUT_DIR", str(self.run_dir)), ("NOKO_FORMAL_RAVEN", "/elsewhere/raven")):
            with self.subTest(name=name, value=value), patch.dict(os.environ, {name: value}):
                self.refuse("profile|invalid formal|executable overrides")
        self.scan.assert_not_called()

    def test_trace_request_cannot_use_another_seed_or_destination(self):
        self.prepare("browser-runs")
        original = self.tail
        self.tail = ["--seed=42" if arg == "--seed=12345" else arg for arg in original]
        self.refuse("outside the nine")
        self.tail = [*original[:-1], str(self.work / "elsewhere" / "{test}.itf.json")]
        self.refuse("outside the nine")
        self.tail = original
        occupied = self.destination / "keep"
        occupied.write_text("existing content")
        with self.assertRaisesRegex(ValueError, "empty ITF destination"):
            with self.admit():
                self.fail("admitted into an occupied destination")
        self.assertEqual(occupied.read_text(), "existing content")
        self.scan.assert_not_called()

    def test_pinned_bytes_and_source_aliases(self):
        self.prepare("browser-check")
        source = self.checkout / prior.BROWSER
        original = source.read_bytes()
        for change in (b"\n// import comment\n", b"\nimport\nX.*\n", b"\nmodule additional {}\n"):
            source.write_bytes(original + change)
            self.refuse("changed or aliased model")
        source.write_bytes(original)
        renamed = source.with_suffix(".original")
        source.rename(renamed)
        source.symlink_to(renamed)
        self.refuse("changed or aliased model")
        self.scan.assert_not_called()

    def test_fingerprint_pins_all_other_input_fields(self):
        self.prepare("quint-invariant")
        for field, change in (
            ("files", lambda value: value.pop(prior.SIBLING)),
            ("files", lambda value: value.update(extra={"sha256": "unexpected"})),
            ("executable", lambda value: value.update(resolved=prior.RAVEN)),
            ("tools", lambda value: value["raven"].update(sha256="unexpected")),
            ("drivers", lambda value: value.update({"formal.py": "unexpected"})),
            ("env", lambda value: value.update(QUINT_SEED="0")),
            ("argv", lambda value: value.append("--input=extra")),
        ):
            with self.subTest(field=field):
                changed = deepcopy(self.inputs)
                change(changed[field])
                self.scan.return_value = evidence.key(changed), changed
                self.refuse("unreviewed current fingerprint")

    def test_missing_slot_does_not_create_directories(self):
        self.prepare("browser-check")
        absent = self.work / "missing-slots"
        with patch.dict(os.environ, NOKO_CHECK_SLOTS=str(absent)):
            self.refuse("missing-slots")
        self.assertFalse(absent.exists())


class GateDispatchTests(unittest.TestCase):
    def test_gate_routes_exact_browser_commands_and_retains_normal_dispatch(self):
        spec = importlib.util.spec_from_file_location("web_gate", ROOT / "odin/localweb/check.py")
        gate = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(gate)
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory).resolve()
            calls = {}

            def capture(label, argv, **_):
                calls[label] = list(map(str, argv))
                return "holds preserved: veil, 2035 states\nholds safe: veil, 2556 states\n"

            controls = [
                patch.object(gate, "browser_mutations_match", return_value=True),
                patch.object(gate, "trace_inventory"), patch.object(gate, "count_trace_rows"),
            ]
            with controls[0], controls[1], controls[2]:
                gate.formal(capture, "quint-check", [prior.RAVEN, "quint", "check", gate.MODEL], prior_work=work)
                gate.named_traces(capture, "quint-runs", gate.MODEL, work / "traces", prior_work=work)
                gate.simulate(capture, "quint-invariant", gate.MODEL, "safe", 30, prior_work=work)
                gate.browser_formal_and_replay(capture, work, work)
            self.assertEqual({label: argv for label, argv in calls.items() if argv[2] == gate.BROWSER_PRIOR},
                             {command.name: ["python3", "-B", gate.BROWSER_PRIOR, str(work), *command.tail(work)]
                              for command in prior.COMMANDS})
            self.assertEqual(calls["web-step-check"],
                             ["python3", "-B", gate.FORMAL, prior.RAVEN, "quint", "check", gate.STEP_MODEL])
            self.assertEqual(calls["veil-ready"], [prior.RAVEN, "veil", "install", "--check"])
            self.assertIn(gate.BROWSER_REPLAY, calls["browser-jsc-replay"])
            gate.formal(capture, "normal", [prior.RAVEN, "quint", "check", gate.MODEL])
            self.assertEqual(calls["normal"],
                             ["python3", "-B", gate.FORMAL, prior.RAVEN, "quint", "check", gate.MODEL])


if __name__ == "__main__":
    unittest.main()
