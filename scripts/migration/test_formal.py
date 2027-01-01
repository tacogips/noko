"""Offline evidence tests. No prover or simulator is launched."""
import contextlib
import importlib.util
import json
import sys
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import completion_gate
import formal


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.calls = []
        self.key = lambda: ("abc", {"seconds": 180})
        self.statuses = [0]
        self.trace = None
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
        return formal.execute(self.root, self.key, command, 180, traces=self.trace)

    def test_pass_and_log_integrity(self):
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(self.invoke(), 0)
        row = json.loads((self.root / "abc.json").read_text())
        Path(row["log"]).write_text("changed")
        self.statuses = [1, 0]
        self.assertEqual(self.invoke(), 1)
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(self.calls, [False] * 3)

    def test_restore_traces(self):
        self.trace = self.root / "{test}.itf.json"
        target = self.root / "sample.itf.json"
        self.assertEqual(self.invoke(), 0)
        target.unlink()
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(target.read_text(), "trace")
        self.assertEqual(self.calls, [False])

    def test_timeout_is_not_a_pass_or_retried(self):
        self.statuses = [124]
        self.assertEqual(self.invoke(), 124)
        self.assertEqual(self.invoke(), 124)
        self.assertEqual(json.loads((self.root / "abc.json").read_text())["result"], "no verdict")

    def test_kill_exactly_one_exclusive_retry(self):
        self.statuses = [-9, 137]
        self.assertEqual(self.invoke(), 137)
        self.assertEqual(self.invoke(), 137)
        self.assertEqual(self.calls, [False, True])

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
            with patch.object(module, "ROOT", root):
                return module.fingerprint(["lean", "prove", "Proof.lean"], spec, 180, binary, "pin")[0]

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
        sensitive = '#eval IO.FS.readFile "local.txt"\n' + proof
        self.assertNotEqual(key(first, b"binary from A", receipt, proof_text=sensitive),
                            key(second, b"binary from B", receipt, proof_text=sensitive),
                            "location-sensitive proofs must keep separate keys")
        for statement in ("import all Local", "public import Local"):
            entry = statement + "\n" + proof
            self.assertNotEqual(key(first, b"binary from A", receipt, proof_text=entry, imported=sensitive),
                                key(second, b"binary from B", receipt, proof_text=entry, imported=sensitive))

    def test_matching_receipts_and_location_sensitive_imports(self):
        self.compare_receipts(formal)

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
