"""Offline positive and negative controls for Slice A verification evidence."""

import importlib.util
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest

spec = importlib.util.spec_from_file_location("browser_account_gate", Path(__file__).with_name("gate.py"))
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


class GateControls(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()

    def file(self, name, data):
        path = self.root / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(data)
        return path

    def test_source_closure(self):
        path = self.file("consumer/main.odin", b'package main\nimport "core:fmt"\n')
        self.file("consumer/linux_only_linux.odin", b"package main\n")
        baseline = {"consumer/main.odin": {"package": "main", "imports": ["core:fmt"], "loads": [], "links": []}}
        self.assertEqual(gate.odin_graph(self.root, "consumer", "arm64", False), baseline)
        rows = gate.source_rows(self.root, ["consumer/main.odin"])
        gate.check_sources(self.root, rows)
        shadow = self.file("consumer/addition.odin", b"package main\n")
        with self.assertRaisesRegex(gate.GateError, "closure"):
            gate.exact(gate.odin_graph(self.root, "consumer", "arm64", False), baseline, "closure")
        shadow.unlink()
        path.unlink()
        with self.assertRaises(FileNotFoundError):
            gate.check_sources(self.root, rows)
        path.symlink_to(self.root / "consumer/linux_only_linux.odin")
        with self.assertRaisesRegex(gate.GateError, "single-link"):
            gate.check_sources(self.root, rows)

    def test_witness_inventory(self):
        init = SimpleNamespace(inp={"op": "init"}, expected={"phase": "cli"})
        done = SimpleNamespace(inp={"op": "parse"}, expected={"phase": "done"})
        good = [[{"op": "init"}, {"phase": "cli"}], [{"op": "parse"}, {"phase": "done"}]]
        gate.require_witness([init, done], good, "directed")
        for damage in ([init], [init, done, done], [done, init],
                       [init, SimpleNamespace(inp=done.inp, expected={"phase": "live"})]):
            with self.subTest(damage=damage), self.assertRaisesRegex(gate.GateError, "ordered operands"):
                gate.require_witness(damage, good, "directed")
        with self.assertRaisesRegex(gate.GateError, "duplicate key"):
            gate.decode(b'{"same":1,"same":2}')

    def test_stale_evidence(self):
        log = self.file("complete.log", b"complete\n")
        current = gate.key({"argv": ["check"], "revision": "fixture"})
        child = dict(exit=0, cleanup="complete", inputs=current, log=gate.describe(log))
        self.assertEqual(gate.checked_log(child, self.root, current), "complete\n")
        with self.assertRaisesRegex(gate.GateError, "inputs"):
            gate.checked_log(child, self.root, gate.key({"argv": ["verify"], "revision": "fixture"}))

    def test_broken_log(self):
        log = self.file("complete.log", b"complete\n")
        child = dict(exit=0, cleanup="complete", inputs=None, log=gate.describe(log))
        gate.checked_log(child, self.root, None)
        for damaged in (dict(child, exit=None), dict(child, exit=False), dict(child, exit=3),
                        dict(child, cleanup="incomplete")):
            with self.subTest(damage=damaged), self.assertRaisesRegex(gate.GateError, "terminal"):
                gate.checked_log(damaged, self.root, None)
        log.write_bytes(b"corrupt!\n")
        with self.assertRaisesRegex(gate.GateError, "broken evidence"):
            gate.checked_log(child, self.root, None)

    def test_replay_dispatch(self):
        fixture = ("nominal model sha256 model ledger sha256 ledger consumer sha256 binary\n"
                   "nominal native exit 0\nnominal: 1 traces, 2 observed rows including init\n")
        suites = {"fixture_run.itf.json": [None, None]}
        gate.replay_result(fixture, "nominal", "ledger", "binary", "model", suites, [])
        for damaged in (fixture.replace("nominal", "sim"), fixture.replace("exit 0", "exit 1"),
                        fixture.replace("2 observed", "3 observed"), "\n".join(fixture.splitlines()[:2])):
            with self.subTest(damage=damaged), self.assertRaises(gate.GateError):
                gate.replay_result(damaged, "nominal", "ledger", "binary", "model", suites, [])

    def test_wrong_mutation(self):
        inputs = [{"op": "init"}, {"op": "bind", "arg": "wrong_port", "host": "none"}]
        mutation = dict(id="wrongPort", row=1, operand=inputs[1], native=["result", "exit_1", "bound"],
                        before="if observed == requested {", after="if true {")
        clean = [{"result": "initialized"}, {"result": "exit_1"}]
        edited = [{"result": "initialized"}, {"result": "bound"}]
        gate.require_cut(clean, edited, inputs, mutation)
        gate.edit_source("if observed == requested {", mutation)
        for damaged in (clean, [{"result": "bound"}, edited[1]], [edited[0], {"result": "published"}]):
            with self.subTest(damage=damaged), self.assertRaises(gate.GateError):
                gate.require_cut(clean, damaged, inputs, mutation)
        with self.assertRaisesRegex(gate.GateError, "nonunique"):
            gate.edit_source(mutation["before"] * 2, mutation)

    def test_installed_identity(self):
        binary = self.file("build", b"binary")
        installed = self.file("bin/noko", b"binary")
        binary.chmod(0o500)
        installed.chmod(0o500)
        build = dict(binary=gate.executable(binary), mode="none")
        gate.installed_identity(build, installed, "none")
        with self.assertRaisesRegex(gate.GateError, "mode"):
            gate.installed_identity(build, installed, "speed")
        installed.unlink()
        with installed.open("xb") as replacement:
            replacement.write(b"subbed")
        installed.chmod(0o500)
        self.assertEqual(installed.stat().st_size, build["binary"]["length"])
        with self.assertRaisesRegex(gate.GateError, "installed executable bytes"):
            gate.installed_identity(build, installed, "none")
        installed.unlink()
        os.link(binary, installed)
        with self.assertRaisesRegex(gate.GateError, "single-link"):
            gate.installed_identity(build, installed, "none")

    def test_mode_matrix(self):
        gate.complete_modes({"none": {}, "speed": {}}, ("none", "speed"))
        gate.complete_modes({"none": {}}, ("none",))
        with self.assertRaisesRegex(gate.GateError, "mode matrix"):
            gate.complete_modes({"none": {}}, ("none", "speed"))
        with self.assertRaisesRegex(gate.GateError, "mode matrix"):
            gate.complete_modes({"speed": {}, "none": {}}, ("none", "speed"))
        with self.assertRaisesRegex(gate.GateError, "release mode"):
            gate.requested_modes(lambda _: (), "0")
        with self.assertRaisesRegex(gate.GateError, "selected modes"):
            gate.requested_modes(lambda entries: entries[:1], "1")
