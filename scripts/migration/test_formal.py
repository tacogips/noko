"""Offline evidence tests. No prover or simulator is launched."""
import contextlib
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
import sys
from pathlib import Path
import subprocess
import tempfile
import time
import tomllib
import unittest
from unittest.mock import patch

import completion_gate
import formal
import formal_evidence as evidence
import formal_group
import formal_toolhash as toolhash
from formal_gates import PYTHON_GROUPS
import run_checks


MODE_CASES = json.loads(Path(__file__).with_name("formal_mode_cases.json").read_text())


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.calls = []
        self.key = lambda: ("abc", {"seconds": 180})
        self.statuses = [0]
        self.trace = None
        self.search = None
        self.enterContext(patch.dict(os.environ, dict(
            HOME=str(self.root), PATH=str(self.root), QUINT_HOME=str(self.root / "quint"),
            NOKO_FORMAL_CACHE=str(self.root / "tool-evidence"),
            ODIN_CHECK_RELEASE="", RAVEN_VERIFY_FRESH="", CI="", GITHUB_ACTIONS=""), clear=True))
        def run(command, limit, log):
            log.write_text("result")
            if self.trace:
                Path(command[-1].replace("{test}", "sample")).write_text("trace")
            return self.statuses.pop(0)
        self.enterContext(patch.object(formal, "run", run))
        self.enterContext(patch.object(formal, "budget", lambda alone:
                                      contextlib.nullcontext(self.calls.append(alone))))
        self.enterContext(patch.object(formal, "report", lambda row, reused=False: row["exit"]))

    def invoke(self):
        command = ["quint", "test"]
        if self.trace:
            command += ["--out-itf", str(self.trace)]
        return formal.execute(self.root, self.key, command, 180, traces=self.trace, search=self.search)

    def pass_attempt(self):
        return evidence.origin(self.root / "abc.json", self.root)[0]

    def test_pass_and_log_integrity(self):
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(self.invoke(), 0)
        row = self.pass_attempt()
        Path(row["streams"]["stdout"]["path"]).write_text("changed")
        self.statuses = [1, 0]
        self.assertEqual(self.invoke(), 1)
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(self.statuses, [])

    def test_restore_traces(self):
        self.trace = self.root / "{test}.itf.json"
        target = self.root / "sample.itf.json"
        self.assertEqual(self.invoke(), 0)
        target.unlink()
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(target.read_text(), "trace")
        self.assertEqual(self.statuses, [])

    def test_timeout_is_not_a_pass_or_retried(self):
        self.search = "fixed"
        self.statuses = [124]
        self.assertEqual(self.invoke(), 124)
        self.key = lambda: ("changed-wrapper", {"seconds": 180})
        with patch.dict(os.environ, RAVEN_VERIFY_FRESH="1"):
            self.assertEqual(self.invoke(), 124)
        self.assertEqual(evidence.read(self.root / "search-fixed.json")["exit"], 124)

    def test_kill_exactly_one_exclusive_retry(self):
        self.search = "fixed"
        self.statuses = [-9, 137]
        self.assertEqual(self.invoke(), 137)
        self.assertEqual(self.calls, [False, True])
        self.key = lambda: ("changed-wrapper", {"seconds": 180})
        self.assertEqual(self.invoke(), 137)
        self.assertEqual(self.statuses, [])

    def test_changed_during_run(self):
        keys = iter(["abc", "abc", "changed"])
        self.key = lambda: (next(keys), {})
        self.assertEqual(self.invoke(), 1)

    def test_key_tracks_transitive_imports_options_and_revision(self):
        for suffix, statement in [(".lean", "import {}"), (".qnt", 'import {}.* from "{}"')]:
            a, b, c = [self.root / (name + suffix) for name in ("A", "B", "C")]
            a.write_text(statement.format("B", "B"))
            b.write_text(statement.format("C", "C"))
            c.write_text("first")
            def key(option="safe", rev="old", seconds=180):
                return formal.fingerprint([option], a, seconds, Path(__file__), rev)[0]
            before = key()
            c.write_text("second")
            self.assertEqual(len({before, key(), key("other"), key(rev="new"), key(seconds=181)}), 5)

    def test_fresh_pass_does_not_reset_the_consumed_isolated_retry(self):
        self.search = "fixed"
        self.statuses = [-9, 0, -9]
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(self.calls, [False, True])
        with patch.dict(os.environ, RAVEN_VERIFY_FRESH="1"):
            self.assertEqual(self.invoke(), -9)
            self.assertEqual(self.invoke(), -9)
        self.assertEqual(self.calls, [False, True, False, False])
        self.assertEqual(self.statuses, [])

    def test_interrupted_retry_stays_open(self):
        self.search = "fixed"
        evidence.write(self.root / "search-fixed.json", {"state": "running", "retry": True})
        with self.assertRaisesRegex(ValueError, "interrupted"):
            self.invoke()
        self.assertEqual(self.statuses, [0])

    def test_wrong_violation_does_not_publish(self):
        self.assertEqual(formal.execute(self.root, self.key, ["verify"], 180, search="fixed",
                                        expected=lambda log: formal.verdict(log, "refute", ["safe"])), 1)
        self.assertFalse((self.root / "abc.json").exists())

    def test_readiness_failure_does_not_start_search(self):
        def not_ready():
            raise ValueError("not ready")
        with self.assertRaisesRegex(ValueError, "not ready"):
            formal.execute(self.root, self.key, ["verify"], 180, search="fixed", prerequisite=not_ready)
        self.assertFalse((self.root / "search-fixed.json").exists())
        self.assertEqual(self.statuses, [0])

    def test_refutation_named_contract_and_default_seed(self):
        log = self.root / "test.log"
        log.write_text("violated safe2: Rust, seed 42\n")
        self.assertFalse(formal.verdict(log, "refute", ["safe"]))
        self.assertTrue(formal.verdict(log, "refute", ["safe2"]))
        first = formal.search_arguments("refute", ["safe"])
        self.assertEqual(first, formal.search_arguments("refute", ["safe", "--seed=42"]))
        self.assertNotEqual(first, formal.search_arguments("refute", ["safe", "--seed=12345"]))

    def test_combined_verdict_requires_exact_names_and_no_adverse_rows(self):
        log = self.root / "output.log"
        for line in ("holds defined, safe: veil, 7 states", "holds safe: veil\nholds defined: veil"):
            log.write_text(line + "\n")
            self.assertTrue(formal.verdict(log, "verify", ["safe", "defined"]))
            self.assertFalse(formal.verdict(log, "refute", ["defined", "safe"]))
            self.assertFalse(formal.verdict(log, "verify", ["safe"]))
        for text in ("holds defined, safe2: veil", "holds defined, safe, safe: veil",
                     "holds defined, safe: veil\nviolated safe: simulator",
                     "holds defined, safe: veil\nraven: no verdict: timeout",
                     "holds defined, safe: veil\nholds", "holds defined, safe: "):
            log.write_text(text + "\n")
            self.assertFalse(formal.verdict(log, "verify", ["safe", "defined"]), text)

    def test_reuse_only_never_starts_a_solver(self):
        with self.assertRaisesRegex(ValueError, "reuse only"):
            formal.execute(self.root, self.key, ["quint", "test"], 180, reuse_only=True)
        self.assertEqual(self.statuses, [0])
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(formal.execute(self.root, self.key, ["quint", "test"], 180, reuse_only=True), 0)
        self.assertEqual(self.statuses, [])

    def test_recheck_preserves_parser_failure_and_binds_both_records(self):
        command = ["raven", "quint", "verify", "sample.qnt", "--invariants", "defined", "safe"]
        bridge = formal.transcripts
        # This fixture exercises the bridge's reviewed pair. Live driver adoption
        # is checked separately by the independent origin reader.
        drivers = {**formal.drivers(), "formal.py": bridge.CURRENT_DRIVER}
        inputs = dict(version=3, drivers=drivers, argv=command[1:], raven="pinned")
        old_drivers = {name: value for name, value in drivers.items() if name != "formal_transcripts.py"}
        old_drivers["formal.py"] = bridge.OLD_DRIVER
        old = dict(inputs, drivers=old_drivers)
        self.assertEqual(bridge.prior_inputs(inputs), old)
        key = evidence.key(old)
        attempt = self.root / (key[:12] + ".example")
        attempt.mkdir()
        log = attempt / "output.log"
        log.write_text("holds defined, safe: veil, 17 states\n")
        streams = dict(stdout=evidence.describe(log))
        original = dict(key=key, inputs=old, argv=command, processExit=0, result="unexpected verdict",
                        streams=streams, started=1, retry=False, exit=1, cleanup="complete", products=[])
        history = dict(log=str(log), state="complete", exit=0, retry=False, started=1, streams=streams)
        source = attempt / "result.json"
        evidence.write(source, original)

        def review(record=history, current=inputs):
            return bridge.review_combined(
                self.root, record, current, command,
                lambda path: formal.verdict(path, "verify", ["defined", "safe"]))

        receipt = dict(verdict="verified from combined transcript", source=evidence.describe(source),
                       inputs=inputs, key=evidence.key(inputs), streams=streams)
        self.assertEqual(review(), dict(receipt, exit=0))
        self.assertEqual(evidence.read(source), original)
        receipt_path = self.root / ("review-" + evidence.key(receipt) + ".json")
        self.assertEqual(list(self.root.glob("review-*.json")), [receipt_path])
        self.assertEqual(evidence.read(receipt_path), receipt)
        self.assertIsNone(review(dict(history, exit=124)))
        self.assertIsNone(review(dict(history, state="running")))
        self.assertIsNone(review(dict(history, streams={})))
        self.assertIsNone(review(current=dict(inputs, raven="different")))
        for driver in ("formal.py", "formal_transcripts.py"):
            with self.subTest(unreviewed_driver=driver):
                self.assertIsNone(review(current=dict(inputs, drivers={**drivers, driver: "0" * 64})))
        evidence.write(source, dict(original, processExit=1), replace=True)
        self.assertIsNone(review())
        evidence.write(source, original, replace=True)
        log.write_text("holds defined, safe: veil, 18 states\n")
        self.assertIsNone(review())

    def test_corrupt_trace_bundle_reruns_original_producer(self):
        self.trace = self.root / "{test}.itf.json"
        target = self.root / "sample.itf.json"
        self.assertEqual(self.invoke(), 0)
        target.unlink()
        Path(self.pass_attempt()["products"][0]["path"]).write_text("truncated")
        self.statuses = [0]
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(self.statuses, [])
        self.assertEqual(target.read_text(), "trace")

    def test_mandatory_fresh_runs_even_with_valid_direct_origin(self):
        self.statuses = [0, 0]
        self.assertEqual(self.invoke(), 0)
        with patch.dict(os.environ, GITHUB_ACTIONS="true"):
            self.assertEqual(self.invoke(), 0)
        self.assertEqual(self.statuses, [])
        self.assertEqual(len(list(self.root.glob("abc.*/result.json"))), 2)

    def test_search_outcome_survives_a_new_pass_store(self):
        self.statuses = [124]
        authority = self.root / "shared"
        command = ["quint", "verify"]
        self.assertEqual(formal.execute(self.root / "first", self.key, command, 180, search="fixed",
                                        history_folder=authority), 124)
        self.assertEqual(formal.execute(self.root / "second", self.key, command, 180, search="fixed",
                                        history_folder=authority), 124)
        self.assertEqual(self.statuses, [])

    def test_unrelated_project_config_and_empty_directories_do_not_change_direct_key(self):
        proof = self.root / "Good.lean"
        proof.write_text("theorem t : True := trivial\n")
        with patch.object(formal, "ROOT", self.root):
            def key():
                return formal.fingerprint(["lean", "prove", str(proof)], proof, 180,
                                          Path(__file__), "r")[0]
            before = key()
            (self.root / "raven.json").write_text('{"version":1,"skip":{"Elsewhere.lean":"Other check"}}')
            (self.root / "empty").mkdir()
            self.assertEqual(before, key())

    def test_generated_lean_keys_require_the_same_source_and_template(self):
        proof = self.root / "Prompt.lean"
        template = self.root / "Vectors.lean.in"
        proof.write_bytes(b"def p := 1\n")
        template.write_bytes(b"#eval p\n")
        def inputs(directory):
            directory.mkdir(exist_ok=True)
            spec = directory / "Vectors.lean"
            spec.write_bytes(proof.read_bytes() + template.read_bytes())
            return formal.fingerprint(["lean", str(spec)], spec, 180, Path(__file__), "r",
                                      (proof, template), generated=True)[0]
        before = inputs(self.root / "one")
        self.assertEqual(before, inputs(self.root / "two"))
        template.write_bytes(b"#eval p + 1\n")
        self.assertNotEqual(before, inputs(self.root / "two"))

    def test_final_nomination(self):
        plan = dict(commit="head", readyForFinal=True, complete=False, slices=[], gaps=[])
        with patch.object(completion_gate, "git", lambda arg, *_: "head" if arg == "rev-parse" else ""):
            self.assertFalse(completion_gate.plan_errors(plan, {}, {}))
            self.assertTrue(completion_gate.plan_errors(plan, {"finalAttempt": "head"}, {}))
            for bad in (dict(plan, complete=True), dict(plan, slices=[{}]), dict(plan, gaps=["open"])):
                self.assertTrue(completion_gate.plan_errors(bad, {}, {}))

    def test_preview_expires_and_rejects_a_replaced_binary(self):
        owner = self.root / "preview"
        binary = owner / "bin/raven"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"preview")
        setting = self.root / "noko-formal.json"
        setting.write_text(json.dumps(dict(checkout=str(owner), replaces="old",
                                           revision="new", sha256=formal.digest(binary))))
        def git(directory, _cmd, arg):
            if arg == "--absolute-git-dir":
                return str(self.root)
            return "new" if directory == owner else link
        link = "old"
        installed = self.root / "bin/raven"
        installed.parent.mkdir()
        installed.touch()
        output = self.root / "output with spaces"
        with (patch.object(formal, "ROOT", self.root), patch.object(formal, "git", git),
              patch.dict(formal.os.environ, {"NOKO_FORMAL_RAVEN": "", "RAVEN_OUTPUT_DIR": ""}),
              patch.object(formal.subprocess, "check_output", return_value=f"{output}\n") as query):
            self.assertEqual(formal.selected_raven(), (binary, owner))
            binary.write_bytes(b"other")
            with self.assertRaises(ValueError):
                formal.selected_raven()
            link = "merged"
            self.assertEqual(formal.selected_raven(), (output / "raven", self.root / "vendor/raven"))
            query.assert_called_once_with([installed, "home", "--project", self.root], cwd=self.root, text=True)
            installed.unlink()
            with self.assertRaisesRegex(ValueError, "mise run noko:raven-bootstrap"):
                formal.selected_raven()

    def compare_receipts(self, module):
        first, second = (self.root / name for name in ("checkout A", "checkout B"))
        proof = "theorem t : True := trivial\n"
        receipt = dict(pin="pin", sources={"cli/main.odin": "source"}, mode="-o:none",
                       recipe="recipe", odin=["/compiler/odin", "compiler digest", "compiler version"])
        lean = self.lean_distribution()

        def key(root, binary_bytes, fields, *, recorded=None, proof_text=proof, imported=None):
            binary = root / "bin/raven"
            binary.parent.mkdir(parents=True, exist_ok=True)
            binary.write_bytes(binary_bytes)
            reference = dict(fields, executable=formal.digest(binary) if recorded is None else recorded)
            binary.with_name(".raven-bootstrap.json").write_text(json.dumps(reference))
            spec = root / "Proof.lean"
            spec.write_text(proof_text)
            if imported is not None:
                (root / "Local.lean").write_text(imported)
            with contextlib.chdir(root), patch.object(module, "ROOT", root), \
                    patch.dict(os.environ, RAVEN_TOOL_LEAN=str(lean)):
                operand = spec.relative_to(root)
                return module.fingerprint(["lean", "prove", str(operand)], operand, 180, binary, "pin")[0]

        original = key(first, b"binary from A", receipt)
        self.assertEqual(original, key(second, b"binary from B", receipt), "equal sources must share keys")
        self.assertEqual(original, key(second, b"binary from B", dict(
            receipt, odin=["/other/path", *receipt["odin"][1:]])))
        for name, value in {
            "pin": "another pin", "sources": {"cli/main.odin": "changed"}, "mode": "another mode",
            "recipe": "another recipe", "odin": [*receipt["odin"][:2], "new version"],
        }.items():
            self.assertNotEqual(original, key(second, b"binary from B", dict(receipt, **{name: value})), name)
        self.assertNotEqual(original, key(second, b"binary from B", receipt, recorded="stale"),
                            "foreign binary must change the key")
        self.assertNotEqual(original, key(second, b"binary from B", dict(receipt, odin="broken")))
        self.assertNotEqual(original, key(second, b"binary from B", dict(
            receipt, odin=[receipt["odin"][0], "different compiler bytes", receipt["odin"][2]])))
        sensitive = '#eval IO.FS.readFile "local.txt"\n' + proof
        self.assertNotEqual(key(first, b"binary from A", receipt, proof_text=sensitive),
                            key(second, b"binary from B", receipt, proof_text=sensitive),
                            "location-sensitive proofs must keep separate keys")
        for statement in ("import all Local", "public import Local"):
            entry = statement + "\n" + proof
            self.assertNotEqual(key(first, b"binary from A", receipt, proof_text=entry, imported=sensitive),
                                key(second, b"binary from B", receipt, proof_text=entry, imported=sensitive))

    def lean_distribution(self):
        distribution = self.root / "lean"
        binary = distribution / "bin/lean"
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_text("compiler fixture")
        binary.chmod(0o700)
        library = distribution / "lib/lean"
        library.mkdir(parents=True, exist_ok=True)
        (library / "Init.olean").write_text("library fixture")
        return binary

    def test_matching_receipts_and_location_sensitive_imports(self):
        self.compare_receipts(formal)

    def test_direct_proof_shares_only_an_intact_origin_between_checkouts(self):
        lean = self.lean_distribution()
        roots = [self.root / name for name in ("first", "second")]
        for root in roots:
            binary = root / "bin/raven"
            binary.parent.mkdir(parents=True)
            binary.write_text(root.name)
            (root / "bin/.raven-bootstrap.json").write_text(json.dumps(dict(
                executable=formal.digest(binary), pin="pin", sources={"main.odin": "source"},
                mode="-o:none", recipe="recipe", odin=["odin", "digest", "version"])))
            (root / "proofs").mkdir()
            (root / "proofs/Proof.lean").write_text("public import all Imports.Parent\n")
            (root / "Imports").mkdir()
            (root / "Imports/Parent.lean").write_text(
                "/- nested /- comment -/\nimport Ignored\n-/\nimport Imports.Child\n")
            (root / "Imports/Child.lean").write_text("theorem t : True := trivial\n")

        calls = []

        def run(argv, limit, log, *, cwd):
            calls.append((argv, cwd))
            log.write_text("proof passed\n")
            return 0

        def invoke(root, *, home=None, cwd=None, relative=False, reuse_only=False):
            spec = Path("proofs/Proof.lean")
            if not relative:
                spec = root / spec
            options = ["--reuse-only"] if reuse_only else []
            with contextlib.chdir(cwd or root), patch.object(formal, "ROOT", root), \
                    patch.object(formal, "selected_raven", return_value=(root / "bin/raven", root)), \
                    patch.object(formal, "selected_revision", return_value="pin"), \
                    patch.object(formal, "run", run), \
                    patch.dict(os.environ, HOME=str(home or self.root), RAVEN_TOOL_LEAN=str(lean)):
                self.assertEqual(formal.main([*options, "raven", "lean", "prove", str(spec)]), 0)

        first, second = roots
        invoke(first)
        store = formal.store_path()
        index, = store.glob("*.json")
        row, attempt = evidence.origin(index, store)
        original = (attempt / "result.json").read_bytes()
        invoke(second, home=self.root / "second-home", relative=True, reuse_only=True)
        self.assertEqual([cwd for _, cwd in calls], [first])
        self.assertEqual((attempt / "result.json").read_bytes(), original)
        self.assertEqual(row["argv"][-1], str(first / "proofs/Proof.lean"))

        bootstrap = second / "bin/.raven-bootstrap.json"
        matching_receipt = bootstrap.read_text()
        bootstrap.write_text(json.dumps(dict(json.loads(matching_receipt), recipe="different recipe")))
        with self.assertRaisesRegex(ValueError, "reuse only"):
            invoke(second, relative=True, reuse_only=True)
        bootstrap.write_text(matching_receipt)
        self.assertEqual([cwd for _, cwd in calls], [first])

        (attempt / "output.log").write_text("damaged\n")
        invoke(second)
        self.assertEqual([cwd for _, cwd in calls], [first, second])

        child = second / "Imports/Child.lean"
        child.write_text(child.read_text() + "theorem u : True := trivial\n")
        invoke(second)
        self.assertEqual(len(calls), 3)
        child.write_text('#eval IO.FS.readFile "local.txt"\n' + child.read_text())
        invoke(second)
        invoke(second, home=self.root / "second-home")
        self.assertEqual(len(calls), 5)
        invoke(second, cwd=first)
        self.assertEqual(len(calls), 6)

    def test_quint_typecheck_key_is_portable_but_search_key_keeps_cwd(self):
        quint = self.root / "quint-raw"
        quint.write_bytes(b"\xcf\xfa\xed\xfenative tool fixture")
        quint.chmod(0o700)
        binary = self.root / "raven"
        binary.write_text("unreceipted Raven")

        def keys(checkout):
            checkout.mkdir()
            model = checkout / "Model.qnt"
            model.write_text("module Model {}\n")
            with contextlib.chdir(checkout), patch.object(formal, "ROOT", checkout), \
                    patch.dict(os.environ, RAVEN_TOOL_QUINT=str(quint)):
                return [formal.fingerprint(["quint", action, str(model)], model, 180, binary, "pin",
                                           actual=formal.file_input(binary))[0]
                        for action in ("check", "verify", "refute")]

        first = keys(self.root / "first")
        second = keys(self.root / "second")
        self.assertEqual(first[0], second[0])
        self.assertNotEqual(first[1], second[1])
        self.assertNotEqual(first[2], second[2])

    def test_direct_proof_fingerprints_the_mise_selected_compiler(self):
        lean = self.lean_distribution()
        mise = self.root / "mise"
        mise.touch(mode=0o700)
        checkout = self.root / "checkout"
        proof = checkout / "proofs/Proof.lean"
        proof.parent.mkdir(parents=True)
        proof.write_text("theorem t : True := trivial\n")
        binary = self.root / "raven"
        binary.write_text("raven fixture")
        query = subprocess.CompletedProcess([], 0, stdout=f"{lean.parents[1]}\n")
        with contextlib.chdir(checkout), patch.object(formal, "ROOT", checkout), \
                patch.object(formal.subprocess, "run", return_value=query) as resolve:
            _, record = formal.fingerprint(["lean", "prove", str(proof)], proof, 180, binary, "pin")
        self.assertEqual(resolve.call_args.args, ([str(mise), "where", "github:leanprover/lean4"],))
        self.assertEqual(record["tools"]["lean"]["sha256"], formal.digest(lean))
        self.assertEqual(record["cwd"], ".")

    def test_receipt_and_place_mutations(self):
        source = Path(formal.__file__).read_text()
        for index, (before, after, failure) in enumerate([
            ('    return "sources:" + hashlib.sha256(json.dumps(built, sort_keys=True).encode()).hexdigest()',
             '    return found', 'equal sources must share keys'),
            ('        if receipt["executable"] != found:\n            return found', '',
             'foreign binary must change the key'),
            ('    return bool(PLACE_SENSITIVE.search(text))', '    return False',
             'location-sensitive proofs must keep separate keys'),
        ], start=2):
            with self.subTest(control=f"M{index}"):
                self.assertEqual(source.count(before), 1)
                path = self.root / f"formal_mutant_{index}.py"
                path.write_text(source.replace(before, after))
                spec = importlib.util.spec_from_file_location(path.stem, path)
                mutant = importlib.util.module_from_spec(spec)
                with patch.object(sys, "path", sys.path[:]):
                    spec.loader.exec_module(mutant)
                with self.assertRaisesRegex(AssertionError, failure):
                    self.compare_receipts(mutant)


class InstalledToolTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.checkout = self.root / "checkout"
        self.checkout.mkdir()
        self.store = self.root / "evidence"
        self.home = self.root / "home"
        self.veil = self.home / ".cache/raven/veil"
        self.raven = self.write(self.root / "raven")
        self.model = self.write(self.checkout / "Model.qnt", "module Model {}")
        self.reads = self.enterContext(patch.object(toolhash, "hash_file", wraps=toolhash.hash_file))
        # Exercise the stat path deterministically even when fixture files are
        # younger than the production clock margin or use a fallback filesystem.
        self.enterContext(patch.object(toolhash, "clock", lambda:
                                       (time.time_ns() + 10 * toolhash.CLOCK_MARGIN, time.monotonic_ns())))
        self.enterContext(patch.object(toolhash, "local_filesystem", return_value=True))
        self.enterContext(patch.object(formal, "ROOT", self.checkout))
        self.enterContext(patch.dict(os.environ, {
            "HOME": str(self.home), "PATH": str(self.root), "NOKO_FORMAL_CACHE": str(self.store),
        }, clear=True))

    def write(self, path, data="fixture", executable=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data)
        if executable:
            path.chmod(0o700)
        return path

    def fingerprint(self, *, bounded=False, spec=None, argv=None):
        return formal.fingerprint(argv or ["quint", "verify"], spec or self.model,
                                  180, self.raven, "pin", bounded_veil=bounded)

    def manifest(self, reference):
        return toolhash.read_manifest(self.store, reference)

    def test_shared_veil_walk_keeps_both_legacy_views_and_warm_reads_no_bytes(self):
        marker = self.write(self.veil / "veil/engine/.quint-built")
        module = self.write(marker.parent / "Imports/Helper.olean.private")
        binary = self.write(marker.parent / ".lake/packages/pkg/bin/helper")
        broad = self.write(marker.parent / "only-bounded.txt")
        evaluator = self.write(self.veil / "rust-evaluator-target/bin/evaluator")
        (marker.parent / ".git").mkdir()
        # An installed workspace with a checkout marker is always read.
        self.fingerprint(bounded=True)
        self.assertIn(module, [call.args[0] for call in self.reads.call_args_list])
        (marker.parent / ".git").rmdir()
        self.reads.reset_mock()
        first = self.fingerprint(bounded=True)
        self.assertCountEqual([call.args[0] for call in self.reads.call_args_list],
                              [marker, module, binary, broad])
        views = first[1]["distributions"]["veil"]
        search_files = self.manifest(views["search"])["files"]
        self.assertEqual(set(map(Path, search_files)), {marker, module, binary, evaluator})
        self.assertEqual(set(map(Path, self.manifest(views["bounded"])["files"])),
                         {marker, module, binary, broad, evaluator})
        self.assertLess(len(json.dumps(first[1])), 5000)
        self.reads.reset_mock()
        self.assertEqual(self.fingerprint()[1]["distributions"]["veil"]["search"], views["search"])
        self.assertEqual(self.fingerprint(bounded=True), first)
        self.reads.assert_not_called()

    def test_xdg_fallback_and_config_and_environment_precedence(self):
        xdg = self.root / "private/cache"
        config_home = self.root / "private/config"
        old = self.write(self.veil / "legacy")
        current = self.write(xdg / "raven/veil/xdg")
        config = config_home / "raven/config.toml"
        selected = self.write(self.root / "configured/config")
        override = self.write(self.root / "override/override")
        with patch.dict(os.environ, XDG_CONFIG_HOME=str(config_home), XDG_CACHE_HOME=str(xdg)):
            views = self.fingerprint(bounded=True)[1]["distributions"]["veil"]
            self.assertEqual(set(self.manifest(views["search"])["files"]), {str(old)})
            self.assertEqual(set(self.manifest(views["bounded"])["files"]), {str(current)})
            direct = self.fingerprint()[1]["distributions"]["veil"]
            self.assertEqual(set(self.manifest(direct["xdgSearch"])["files"]), {str(current)})
            self.write(config, f'[veil]\nhome = "{selected.parent}"\n')
            configured = self.fingerprint(bounded=True)
            self.assertEqual(configured[1]["settings"]["veil"]["home"], str(selected.parent))
            config.write_text(config.read_text() + "extra = 7\n")
            self.assertNotEqual(self.fingerprint(bounded=True)[0], configured[0])
            with patch.dict(os.environ, RAVEN_VEIL_HOME=str(override.parent)):
                views = self.fingerprint(bounded=True)[1]["distributions"]["veil"]
                for reference in views.values():
                    self.assertEqual(set(self.manifest(reference)["files"]), {str(override)})

    def test_installed_lean_and_quint_invalidate_independently_of_direct_sources(self):
        lean = self.write(self.root / "lean-dist/bin/lean", executable=True)
        library = self.write(lean.parents[1] / "lib/lean/Init.olean.server", "first")
        proof = self.write(self.checkout / "Proof.lean", "import Local")
        imported = self.write(self.checkout / "Local.lean")
        quint = self.write(self.root / "quint-dist/bin/quint", executable=True)
        self.write(quint.parents[1] / "package.json", "{}")
        package = self.write(quint.parents[1] / "node_modules/solver/entry.js", "first")
        with patch.dict(os.environ, RAVEN_TOOL_LEAN=str(lean), RAVEN_TOOL_QUINT=str(quint)):
            def prove():
                return self.fingerprint(spec=proof, argv=["lean", "prove", str(proof)])

            original = prove()
            previous = library.stat()
            library.write_text("other")
            os.utime(library, ns=(previous.st_atime_ns, previous.st_mtime_ns))
            self.assertNotEqual(prove()[0], original[0])
            self.reads.reset_mock()
            previous = prove()
            with patch.object(formal, "digest", wraps=formal.digest) as raw:
                self.assertEqual(prove(), previous)
            self.reads.assert_not_called()
            self.assertIn(imported, [call.args[0] for call in raw.call_args_list])
            self.assertIn(lean, [call.args[0] for call in raw.call_args_list])
            self.assertIn(self.raven, [call.args[0] for call in raw.call_args_list])
            imported.write_text("changed proof")
            self.assertNotEqual(prove()[0], previous[0])
            original = self.fingerprint()
            package.write_text("other")
            self.assertNotEqual(self.fingerprint()[0], original[0])

    def test_membership_and_link_retargeting_invalidate_and_cycles_fail_closed(self):
        binary = self.write(self.veil / "bin/solver", "same")
        alternate = self.write(self.veil / "alt/solver", "same")
        link = self.veil / "active"
        link.symlink_to("bin")
        before = self.fingerprint(bounded=True)
        link.unlink()
        link.symlink_to("alt")
        retargeted = self.fingerprint(bounded=True)
        self.assertNotEqual(before[0], retargeted[0])
        view = retargeted[1]["distributions"]["veil"]["bounded"]
        self.assertEqual(self.manifest(view)["files"][str(link / "solver")][0], str(alternate))
        binary.unlink()
        self.assertNotEqual(retargeted[0], self.fingerprint(bounded=True)[0])
        before = self.fingerprint(bounded=True)
        self.write(alternate.parent / "new")
        self.assertNotEqual(before[0], self.fingerprint(bounded=True)[0])
        (alternate.parent / "back").symlink_to("..")
        with self.assertRaisesRegex(ValueError, "cyclic"):
            self.fingerprint(bounded=True)

    def test_corrupt_receipt_and_manifest_and_interrupted_replacement(self):
        metadata = self.write(self.veil / "status", "first")
        original = self.fingerprint(bounded=True)
        folder = self.store / "installed-tools-v1"
        receipt, = folder.glob("receipt-*.json")
        old_data = receipt.read_bytes()
        receipt.write_bytes(old_data.replace(b'"files"', b'"faked"'))
        self.reads.reset_mock()
        self.assertEqual(self.fingerprint(bounded=True), original)
        self.reads.assert_called_once()
        reference = original[1]["distributions"]["veil"]["bounded"]
        manifest = folder / f"manifest-{reference['sha256']}.json"
        manifest.write_text("{}")
        with self.assertRaisesRegex(ValueError, "damaged"):
            self.manifest(reference)
        self.assertEqual(self.fingerprint(bounded=True), original)
        self.manifest(reference)
        old_data = receipt.read_bytes()
        metadata.write_text("other")
        replace = os.replace

        def interrupt(source, target):
            if target == receipt:
                raise KeyboardInterrupt
            replace(source, target)

        with patch.object(toolhash.os, "replace", side_effect=interrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.fingerprint(bounded=True)
        self.assertEqual(receipt.read_bytes(), old_data)
        self.assertEqual(list(folder.glob(".pending-*")), [])
        self.assertNotEqual(self.fingerprint(bounded=True)[0], original[0])

    def test_private_evaluator_copies_share_content_but_not_stat_receipts(self):
        left = self.root / "one/.quint"
        right = self.root / "two/.quint"
        name = "rust-evaluator-arch/bin/evaluator"
        self.write(left / name)
        self.write(right / name)
        with patch.dict(os.environ, QUINT_HOME=str(left)):
            first = self.fingerprint()
        self.reads.reset_mock()
        with patch.dict(os.environ, QUINT_HOME=str(right)):
            self.assertEqual(self.fingerprint(), first)
            self.assertEqual(self.reads.call_args.args[0], right / name)
            self.reads.reset_mock()
            self.assertEqual(self.fingerprint(), first)
            self.reads.assert_not_called()

    def test_unsupported_metadata_is_always_read_and_concurrent_drift_is_rejected(self):
        metadata = self.write(self.veil / "status")
        with patch.object(toolhash, "local_filesystem", return_value=False):
            self.assertEqual(self.fingerprint(bounded=True), self.fingerprint(bounded=True))
        self.assertEqual(self.reads.call_count, 2)
        real_read = toolhash.hash_file

        def changed(path, expected):
            digest = real_read(path, expected)
            metadata.write_text("changed mid-capture")
            return digest

        with patch.object(toolhash, "hash_file", side_effect=changed):
            with self.assertRaisesRegex(ValueError, "changed during capture"):
                self.fingerprint(bounded=True)

    def test_concurrent_callers_share_the_cold_read(self):
        self.write(self.veil / "status")
        with ThreadPoolExecutor(max_workers=2) as executor:
            left, right = executor.map(lambda _: self.fingerprint(bounded=True), range(2))
        self.assertEqual(left, right)
        self.reads.assert_called_once()

    def test_wall_clock_discontinuity_and_external_link_targets_force_reads(self):
        local = self.write(self.veil / "status")
        external = self.write(self.root / "editable/solver")
        (self.veil / "solver").symlink_to(external)
        first = self.fingerprint(bounded=True)
        self.reads.reset_mock()
        self.assertEqual(self.fingerprint(bounded=True), first)
        self.assertEqual([call.args[0] for call in self.reads.call_args_list], [external])
        self.reads.reset_mock()
        with patch.object(toolhash, "clock", lambda:
                          (time.time_ns() + 20 * toolhash.CLOCK_MARGIN, time.monotonic_ns())):
            self.assertEqual(self.fingerprint(bounded=True), first)
        self.assertCountEqual([call.args[0] for call in self.reads.call_args_list], [local, external])

    def test_shared_or_linked_evidence_directory_is_rejected(self):
        self.store.mkdir()
        folder = self.store / "installed-tools-v1"
        shared = self.root / "shared"
        shared.mkdir()
        folder.symlink_to(shared)
        with self.assertRaisesRegex(ValueError, "private installed-tool evidence"):
            self.fingerprint()
        self.assertEqual(list(shared.iterdir()), [])


class GroupTests(unittest.TestCase):
    alpha = "proof Alpha.lean"
    beta = "proof Beta.lean"
    common = "definitions Common.lean"
    one = "model M.qnt (simulate 10x2)"
    two = "model M.qnt (simulate 20x2)"

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.store = self.root / "evidence"
        self.raven = self.root / "tools/raven"
        self.raven.parent.mkdir()
        self.raven.write_bytes(b"fixture executable")
        (self.root / "home").mkdir()
        (self.root / "tmp").mkdir()
        self.config = {"version": 1}
        self.save_config()
        (self.root / "Alpha.lean").write_text("import Common\ntheorem a : True := trivial\n")
        (self.root / "Beta.lean").write_text("theorem b : True := trivial\n")
        (self.root / "Common.lean").write_text("def sample := 1\n")
        (self.root / "M.qnt").write_text("module M {}\n")
        self.groups = {"alpha": (("proof", "Alpha.lean"),), "beta": (("proof", "Beta.lean"),),
                       "both": (("proof", "Alpha.lean"), ("proof", "Beta.lean")), "test": (".",),
                       "model": (("model", "M.qnt"), ("proof", "Alpha.lean"))}
        self.script = []
        self.calls = []
        self.budgets = []
        environment = dict(HOME=str(self.root / "home"), QUINT_HOME=str(self.root / "home/.quint"),
                           PATH=str(self.raven.parent), NOKO_FORMAL_CACHE=str(self.store),
                           NOKO_CHECK_SLOTS=str(self.root / "slots"), TMPDIR=str(self.root / "tmp"),
                           TMP=str(self.root / "tmp"), TEMP=str(self.root / "tmp"), ODIN_CHECK_RELEASE="",
                           RAVEN_VERIFY_FRESH="", CI="", GITHUB_ACTIONS="")
        self.enterContext(patch.dict(os.environ, environment, clear=True))
        self.enterContext(patch.object(formal, "ROOT", self.root))
        self.enterContext(patch.object(formal, "selected_raven", lambda: (self.raven, self.root)))
        self.enterContext(patch.object(formal, "git", lambda *_: "fixture revision"))
        self.enterContext(patch.object(formal, "budget", lambda alone:
                                      contextlib.nullcontext(self.budgets.append(alone))))
        self.enterContext(patch.object(formal, "run", self.run_recording))
        self.enterContext(patch.object(formal_group, "show", lambda _: None))

    def save_config(self):
        (self.root / "raven.json").write_text(json.dumps(self.config))

    def run_recording(self, command, seconds, log, **settings):
        expected, status, result, action = self.script.pop(0)
        self.assertEqual(command, [str(self.raven), "verify", *expected])
        self.assertIsNone(seconds)
        self.assertEqual(settings, dict(cwd=self.root, separate=True))
        log.write_text(result)
        log.with_name("stderr.log").write_text("")
        self.calls.append(expected)
        if action:
            action()
        return status

    def listing(self, operands, parts, *, hits=(), extra=(), unresolved=0):
        lines = []
        for part in parts:
            kind, label = part.split(" ", 1)
            lines.append(f"{kind:12} {label}" + (" [reuse]" if part in hits else ""))
        lines += list(extra)
        lines.append(f"raven verify: {len(parts)} parts, 0 skipped, {unresolved} unresolved")
        self.script.append((["--list", *operands], bool(unresolved), "\n".join(lines) + "\n", None))

    def execution(self, operands, parts, *, fresh=False, hits=(), count=None, status=0, action=None):
        lines = [("reused " + label if label in hits else "ok " + label + " (0.1 s)") for label in parts]
        lines.append(f"raven verify: {len(parts)} passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped")
        if hits or count is not None:
            reused = len(hits) if count is None else count
            lines.append(f"raven verify: {len(parts) - reused} ran, {reused} reused")
        flags = ["--fresh"] if fresh else []
        self.script.append(([*flags, "--jobs", "1", *operands], status, "\n".join(lines) + "\n", action))

    def invoke(self, gate):
        return formal_group.dispatch(formal, gate, self.groups)

    def test_scoped_pass_then_warm_project_reuses_executed_origin(self):
        self.listing(["Alpha.lean"], [self.alpha, self.common])
        self.execution(["Alpha.lean"], [self.alpha, self.common])
        self.assertEqual(self.invoke("alpha"), 0)
        parts = [self.alpha, self.common]
        self.listing(["."], parts, hits=parts)
        self.execution(["."], parts, hits=parts)
        self.assertEqual(self.invoke("test"), 0)
        self.assertEqual(self.budgets, [False, False])
        self.assertEqual(self.script, [])

    def test_lost_origin_repairs_path_with_every_variant_and_dependency(self):
        variants = [self.one, self.two]
        parts = [*variants, self.alpha, self.common]
        self.config["models"] = {"M.qnt": [{"samples": 10, "steps": 2}, {"samples": 20, "steps": 2}]}
        self.save_config()
        self.listing(["."], parts)
        self.execution(["."], parts)
        self.assertEqual(self.invoke("test"), 0)
        origin = next(self.store.glob("group.*/run/stdout.log"))
        # A separate cold origin, if any, can remain valid after corruption of
        # the model-only attempt. Here recreate the proof origin in its scope.
        origin.write_text("truncated")
        self.listing(["Alpha.lean"], [self.alpha, self.common])
        self.execution(["Alpha.lean"], [self.alpha, self.common])
        self.assertEqual(self.invoke("alpha"), 0)
        self.listing(["."], parts, hits=parts)
        self.listing(["M.qnt"], variants)
        self.execution(["M.qnt"], variants, fresh=True)
        self.listing(["."], parts, hits=parts)
        self.execution(["."], parts, hits=parts)
        self.assertEqual(self.invoke("test"), 0)
        self.assertEqual(self.script, [])

    def test_public_direct_search_does_not_relaunch_under_another_alias(self):
        model = self.root / "M.qnt"
        commands = []

        def run(argv, seconds, log, **options):
            commands.append((argv, seconds))
            log.write_text("native search exceeded its limit\n")
            return 124

        arguments = ["quint", "verify", str(model), "--invariant", "safe"]
        with contextlib.chdir(self.root), patch.object(formal, "run", run), \
                patch.object(formal, "ensure_ready", lambda _: None), \
                patch.object(formal, "report", lambda row, reused=False: row["exit"]):
            self.assertEqual(formal.main([".raven/raven", *arguments]), 124)
            with patch.dict(os.environ, RAVEN_VERIFY_FRESH="1"):
                self.assertEqual(formal.main(["bin/raven", *arguments]), 124)
        self.assertEqual(commands, [([str(self.raven), *arguments], 180)])

    def test_public_direct_trace_producer_preserves_the_template_and_restores_bytes(self):
        model = self.root / "M.qnt"
        folder = self.root / "traces"
        folder.mkdir()
        template = folder / "seed-{seq}.itf.json"
        commands = []

        def run(argv, seconds, log, **options):
            self.assertEqual(argv[:-1], ["quint", "run", str(model), "--backend", "rust",
                                         "--n-traces=1", "--seed=17", "--out-itf"])
            commands.append(argv)
            Path(argv[-1].replace("{seq}", "0")).write_bytes(b'{"states": []}\n')
            log.write_text("simulation transcript\n")
            return 0

        arguments = ["quint", "run", str(model), "--backend", "rust", "--n-traces=1",
                     "--seed=17", "--out-itf", str(template)]
        with contextlib.chdir(self.root), patch.object(formal, "run", run), \
                patch.object(formal, "report", lambda row, reused=False: row["exit"]):
            self.assertEqual(formal.main(arguments), 0)
            product = folder / "seed-0.itf.json"
            self.assertEqual(product.read_bytes(), b'{"states": []}\n')
            product.unlink()
            self.assertEqual(formal.main(arguments), 0)
            self.assertEqual(product.read_bytes(), b'{"states": []}\n')
        self.assertEqual(len(commands), 1)

    def test_reversed_overlapping_gates_in_private_homes(self):
        for root in (self.root / "first", self.root / "second"):
            root.mkdir()
        parts = [self.alpha, self.common, self.beta]
        self.listing(["Alpha.lean", "Beta.lean"], parts)
        self.execution(["Alpha.lean", "Beta.lean"], parts)
        with patch.dict(os.environ, HOME=str(self.root / "first")):
            self.assertEqual(self.invoke("both"), 0)
        self.groups["reverse"] = tuple(reversed(self.groups["both"]))
        self.listing(["Beta.lean", "Alpha.lean"], list(reversed(parts)), hits=parts)
        self.execution(["Beta.lean", "Alpha.lean"], list(reversed(parts)), hits=parts)
        with patch.dict(os.environ, HOME=str(self.root / "second")):
            self.assertEqual(self.invoke("reverse"), 0)

    def test_failed_repair_leaves_original_scope_unrun(self):
        parts = [self.alpha, self.common]
        self.listing(["."], parts, hits=parts)
        self.listing(["Alpha.lean"], parts)
        self.execution(["."], parts, fresh=True, status=1)
        self.assertEqual(self.invoke("test"), 1)
        self.assertEqual(self.script, [])
        self.assertEqual(list(self.store.glob("group-pass-*.json")), [])

    def test_no_groups_for_unknown_or_direct_only_gate(self):
        with self.assertRaisesRegex(ValueError, "unknown formal gate"):
            self.invoke("direct")
        self.assertEqual(self.calls, [])

    def test_rejects_late_variant_search_key_and_surprise_search_row(self):
        self.config["models"] = {"M.qnt": [{}, {"engine": {"name": "tlc"}}]}
        self.save_config()
        with self.assertRaisesRegex(ValueError, "only simulation"):
            self.invoke("test")
        self.assertEqual(self.calls, [])
        self.config.pop("models")
        self.save_config()
        self.listing(["."], [self.alpha, self.common], extra=["tool         apalache"])
        with self.assertRaisesRegex(ValueError, "unsupported Raven setup"):
            self.invoke("test")
        self.assertEqual(self.calls, [["--list", "."]])

    def test_ambiguous_runtime_hit_stays_open_and_plans_repair_on_next_call(self):
        parts = [self.alpha, self.common]
        self.listing(["Alpha.lean"], parts)
        self.execution(["Alpha.lean"], parts, count=1)
        with self.assertRaisesRegex(ValueError, "without executed origins"):
            self.invoke("alpha")
        self.assertEqual(list(self.store.glob("group-pass-*.json")), [])
        self.listing(["Alpha.lean"], parts)
        self.listing(["Alpha.lean"], parts)
        self.execution(["Alpha.lean"], parts, fresh=True)
        self.assertEqual(self.invoke("alpha"), 0)

    def test_refuses_unsafe_closure_and_fresh_reuse(self):
        parts = [self.alpha, self.common, self.beta]
        self.listing(["."], parts)
        self.execution(["."], parts, count=1)
        with self.assertRaisesRegex(ValueError, "without executed origins"):
            self.invoke("test")
        self.listing(["."], parts, hits=parts)
        extra = "model M.qnt (simulate 10x2)"
        self.listing(["Alpha.lean", "Beta.lean"], [*parts, extra])
        with self.assertRaisesRegex(ValueError, "outside the reviewed selection"):
            self.invoke("test")
        with patch.dict(os.environ, ODIN_CHECK_RELEASE="1"):
            self.listing(["."], parts, hits=parts)
            self.execution(["."], parts, fresh=True, hits=[self.beta])
            with self.assertRaisesRegex(ValueError, "inconsistent Raven reuse"):
                self.invoke("test")

    def test_drift_and_nonzero_execution_publish_no_pass_index(self):
        parts = [self.alpha, self.common]
        self.listing(["Alpha.lean"], parts)
        self.execution(["Alpha.lean"], parts, action=lambda:
                       (self.root / "Common.lean").write_text("def sample := 2"))
        with self.assertRaisesRegex(ValueError, "inputs changed"):
            self.invoke("alpha")
        self.assertEqual(list(self.store.glob("group-pass-*.json")), [])
        self.listing(["Alpha.lean"], parts)
        self.execution(["Alpha.lean"], parts, status=1)
        self.assertEqual(self.invoke("alpha"), 1)
        self.assertEqual(list(self.store.glob("group-pass-*.json")), [])

    def test_duplicate_json_and_duplicate_modes_fail_before_list(self):
        path = self.root / "raven.json"
        path.write_text('{"version":1,"models":{"M.qnt":[{"seed":1,"seed":2}]}}')
        with self.assertRaisesRegex(ValueError, "duplicate JSON key"):
            self.invoke("test")
        self.save_config()
        with patch.dict(os.environ, RAVEN_ODIN_FLAGS="-vet " + MODE_CASES["duplicate"]):
            with self.assertRaisesRegex(ValueError, "already supply"):
                self.invoke("test")
        self.assertEqual(self.calls, [])

    def test_two_identical_requests_share_one_origin_under_project_lock(self):
        parts = [self.alpha, self.common]
        self.listing(["Alpha.lean"], parts)
        self.execution(["Alpha.lean"], parts)
        self.listing(["Alpha.lean"], parts, hits=parts)
        self.execution(["Alpha.lean"], parts, hits=parts)
        with ThreadPoolExecutor(max_workers=2) as executor:
            requests = [executor.submit(self.invoke, "alpha") for _ in range(2)]
            self.assertEqual([request.result() for request in requests], [0, 0])
        self.assertEqual(len(list(self.store.glob("group-pass-*.json"))), 2)


class CallSiteTests(unittest.TestCase):
    def test_final_body_and_existing_dependencies(self):
        table = tomllib.loads((formal.ROOT / "mise.toml").read_text())["tasks"]
        body = table["test"]["run"]
        self.assertEqual(body.count("python -B scripts/migration/formal.py group test"), 1)
        self.assertIn("bin/raven verify --starter", body)
        self.assertIn("python tests/negative.py", body)
        self.assertEqual(table["verify"]["run"], "bin/raven verify --starter")
        builds, checks = run_checks.closure(table, run_checks.complete(table), build_first=True)
        self.assertLessEqual(set(table["test"]["depends"]), set(builds) | set(checks))
        for name, task in table.items():
            if name != "test":
                self.assertNotIn("formal.py group test\n", task.get("run", ""))

    def test_direct_mode_helpers_match_in_checked_release_and_invalid_modes(self):
        import check_modes

        script = '. scripts/check-modes.sh; printf "%s|%s|%s" "$check_modes" "-o:$check_tool" "$check_plain"'
        for value, expected in MODE_CASES["expectations"]:
            environment = dict(os.environ)
            environment.pop("ODIN_CHECK_RELEASE", None)
            if value is not None:
                environment["ODIN_CHECK_RELEASE"] = value
            with self.subTest(value=value), patch.dict(os.environ, environment, clear=True):
                shell = subprocess.run(["/bin/sh", "-c", script], cwd=formal.ROOT, capture_output=True,
                                       text=True, check=False, env=environment)
                if expected is None:
                    self.assertEqual(shell.returncode, 2)
                    with self.assertRaises(SystemExit):
                        check_modes.tool()
                else:
                    self.assertEqual(shell.returncode, 0, shell.stderr)
                    self.assertEqual(shell.stdout, expected)
                    modes = " ".join(check_modes.select(("none", "speed")))
                    self.assertEqual("|".join((modes, check_modes.tool(), " ".join(check_modes.plain()))), expected)

    def test_scoped_requests_at_their_own_call_sites(self):
        table = tomllib.loads((formal.ROOT / "mise.toml").read_text())["tasks"]
        for gate in formal_group.GROUPS.keys() - {"test"}:
            body = table[gate]["run"]
            source = PYTHON_GROUPS.get(gate)
            if source:
                self.assertIn(source, body)
                text = (formal.ROOT / source).read_text()
                self.assertEqual(text.count(f'"group", "{gate}"'), 1)
            else:
                self.assertEqual(body.count("scripts/migration/formal.py group " + gate), 1)
        model = table["model"]["run"]
        self.assertTrue(model.endswith("quint verify specs/counter.qnt --invariant safe"))


class OriginDriverTests(unittest.TestCase):
    pins = {
        "formal.py": "d079d6929af0cb878fb16436017d59003aa992e69f6d3949cfa83e980bc975cd",
        "formal_evidence.py": "4c0cb948242ae2e3409add6e5ea904b633ffa84252f92bd0fc50fee8d3aaaed2",
        "formal_toolhash.py": "34806574147625e533bb623e858cf7f5ab4579271ff21869547b6d08c7fba074",
        "formal_transcripts.py": "d32a799f3342c0b6299eddc459df8eac2c6d20337c09530ef2c046a81b01c40d",
    }

    def test_literal_origin_driver_tuple_and_each_changed_driver_refuse_before_wrapper(self):
        import formal_origin

        self.assertEqual(formal.drivers(), self.pins)
        self.assertEqual(formal_origin.PINS, self.pins)
        self.assertEqual(formal.transcripts.CURRENT_DRIVER, self.pins["formal.py"])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            raven = root / "raven"
            raven.write_text("Raven fixture")
            (root / "Model.qnt").write_text("module Model {}\n")
            with contextlib.chdir(root), patch.object(formal, "ROOT", root), \
                    patch.object(formal, "selected_raven", return_value=(raven, root)), \
                    patch.dict(os.environ, {"HOME": str(root), "NOKO_FORMAL_CACHE": str(root / "store")},
                               clear=True), patch.object(formal_origin, "wrapper_call") as wrapper:
                for name in self.pins:
                    with self.subTest(driver=name), patch.object(formal, "drivers",
                                                                  return_value=dict(self.pins, **{name: "0" * 64})):
                        with self.assertRaisesRegex(ValueError, "unreviewed formal store implementation"):
                            formal_origin.run(["raven", "quint", "check", "Model.qnt"])
                wrapper.assert_not_called()

    def test_portable_and_place_sensitive_shapes_cannot_read_single_name_pass(self):
        bridge = formal.transcripts
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            for shape in (
                {"argv": ["quint", "check", "Model.qnt"], "cwd": ".", "tools": {"raven": "sources:fixture"}},
                {"argv": ["lean", "prove", "Proof.lean"], "place": str(root)},
                {"argv": ["lean", "prove", "Proof.lean"]},
                {"cwd": "."}, {"tools": {"raven": "sources:fixture"}},
                {"place": None}, {"home": None}, {"environmentSha256": None}, {"generated": None},
            ):
                with self.subTest(shape=shape):
                    current = dict(version=3, drivers=self.pins, **shape)
                    old_drivers = {name: value for name, value in self.pins.items() if name != "formal_transcripts.py"}
                    old_drivers["formal.py"] = bridge.OLD_DRIVER
                    old = dict(current, drivers=old_drivers)
                    index = root / (evidence.key(old) + ".json")
                    evidence.write(index, {"manifest": "fabricated"})
                    with patch.object(formal, "direct_origin") as lookup:
                        self.assertIsNone(bridge.previous_pass(root, current, None, False, lookup, None))
                        lookup.assert_not_called()
                    index.unlink()
            local = dict(version=3, drivers=self.pins, argv=["quint", "check", "Model.qnt"])
            self.assertEqual(bridge.prior_inputs(local), dict(local, drivers=old_drivers))
            for old_formal, old_bridge in (
                ("cec84cad4e71b1d42fae3dc265cf670af9e7bb36131783c7455d8d610a3745d0",
                 "7a727d4e5c63b141c5e14a78eb396b8cb3b7060afd490179d6c8d4d53a7e9f49"),
                (self.pins["formal.py"], "7a727d4e5c63b141c5e14a78eb396b8cb3b7060afd490179d6c8d4d53a7e9f49"),
            ):
                drivers = dict(self.pins, **{"formal.py": old_formal, "formal_transcripts.py": old_bridge})
                self.assertIsNone(bridge.prior_inputs(dict(local, drivers=drivers)))


if __name__ == "__main__":
    unittest.main()
