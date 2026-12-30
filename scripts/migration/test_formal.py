"""Offline evidence tests. No prover or simulator is launched."""
import contextlib
import json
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
        self.root = Path(work.name)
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
        with patch.object(formal, "git", git), patch.dict(formal.os.environ, NOKO_FORMAL_RAVEN=""):
            self.assertEqual(formal.selected_raven(), (binary, owner))
            binary.write_bytes(b"other")
            with self.assertRaises(ValueError):
                formal.selected_raven()
            link = "merged"
            self.assertEqual(formal.selected_raven()[1], formal.ROOT / "vendor/raven")
