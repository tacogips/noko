"""Coordinator controls. Run via unittest discover with Python -B."""
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import shlex
import sys
import tempfile
import unittest
from unittest.mock import patch

import stage


class StageTest(unittest.TestCase):
    def setUp(self):
        scratch = self.enterContext(tempfile.TemporaryDirectory(prefix="deskproof-stage-test."))
        self.root = Path(scratch).resolve()
        self.checkout = self.root / "checkout"
        self.checkout.mkdir(mode=0o700)
        self.output = self.checkout / ".raven"
        self.output.mkdir(mode=0o700)
        self.work = self.root / "work"
        self.work.mkdir(mode=0o700)
        self.inputs = self.root / "inputs"
        self.inputs.mkdir(mode=0o700)

    def file(self, name, data=b"data", mode=0o400):
        return stage.write(self.inputs / name, data, mode)

    def fixture(self):
        for name in stage.SHARED:
            (self.checkout / name).mkdir()
        odin = self.checkout / "odin"
        odin.mkdir()
        (odin / "appservice").mkdir()
        (odin / "appservice/base_darwin.odin").write_text("package appservice\n")
        (odin / "appservice/base_darwin_test.odin").write_text("excluded")
        (odin / "proofs").mkdir()
        (odin / "proofs/ignored").write_text("excluded")
        replay = odin / "one/replay"
        replay.mkdir(parents=True)
        shared = self.checkout / "tests/replay_scratch"
        shared.mkdir()
        (shared / "replay_scratch.odin").write_text("pinned linked source")
        (replay / "replay_scratch.odin").symlink_to("../../../tests/replay_scratch/replay_scratch.odin")
        plist = self.checkout / stage.PLIST
        plist.parent.mkdir(parents=True)
        plist.write_bytes(b"plist")
        step = self.file("owner_steps_darwin.odin", b"package appservice\n")
        entry = self.file("main_darwin.odin", b"package main\n")
        delta = {"odin/appservice/owner_steps_darwin.odin": step,
                 "odin/deskproof_entry/main_darwin.odin": entry}
        return stage.tree_snapshot(self.checkout), stage.inspect_file(plist), delta

    def test_stage_exact_membership_and_existing_link(self):
        baseline, plist, delta = self.fixture()
        result = stage.stage_tree(self.work, self.checkout, baseline, plist, delta)
        self.assertEqual(result, stage.manifest(self.work, checkout=self.checkout))
        self.assertEqual(stage.production(self.checkout / "odin").keys(),
                         {"appservice/base_darwin.odin", "one/replay/replay_scratch.odin"})
        self.assertEqual(set(result), {
            "odin", "odin/appservice", "odin/appservice/base_darwin.odin",
            "odin/one", "odin/one/replay", "odin/one/replay/replay_scratch.odin",
            "tests", "vendor", "examples", "packaging", "packaging/desktop",
            str(stage.PLIST), "odin/appservice/owner_steps_darwin.odin",
            "odin/deskproof_entry", "odin/deskproof_entry/main_darwin.odin",
        })
        self.assertEqual((self.work / stage.PLIST).read_bytes(), b"plist")
        self.assertEqual(result["tests"]["target"], str(self.checkout / "tests"))
        self.assertEqual(result["odin/one/replay/replay_scratch.odin"]["sha256"],
                         hashlib.sha256(b"pinned linked source").hexdigest())
        extra = self.work / "odin/appservice/unplanned_darwin_test.odin"
        extra.write_bytes(b"unexpected test")
        self.assertNotEqual(result, stage.manifest(self.work, checkout=self.checkout))

    def test_source_drift_and_redirect_stop_before_copy(self):
        baseline, plist, delta = self.fixture()
        step = next(iter(delta.values()))
        step.path.chmod(0o600)
        step.path.write_bytes(b"bad" * (step.size // 3) + b"x" * (step.size % 3))
        step.path.chmod(0o400)
        with self.assertRaisesRegex(stage.Rejected, "digest changed"):
            stage.stage_tree(self.work, self.checkout, baseline, plist, delta)
        self.assertEqual(list(self.work.iterdir()), [])
        injected = self.checkout / "odin/appservice/injected.odin"
        injected.symlink_to(step.path)
        with self.assertRaisesRegex(stage.Rejected, "unexpected source link"):
            stage.stage_tree(self.work, self.checkout, baseline, plist, delta)
        self.assertEqual(list(self.work.iterdir()), [])

    def test_stage_collision_does_not_replace_production(self):
        baseline, plist, delta = self.fixture()
        original = "odin/appservice/base_darwin.odin"
        with self.assertRaisesRegex(stage.Rejected, "staging collision"):
            stage.stage_tree(self.work, self.checkout, baseline, plist,
                             {original: next(iter(delta.values()))})
        self.assertEqual((self.work / original).read_bytes(), b"package appservice\n")
        self.assertEqual((self.checkout / original).read_bytes(), b"package appservice\n")

    def test_failed_build_receipt_without_invocation(self):
        baseline, plist, _ = self.fixture()
        plan = stage.BuildPlan("owner", "1" * 40, stage.check_modes.tool(),
                               self.file("compiler", b"uninvoked", 0o500), baseline, plist,
                               {}, {}, (), {}, ())
        output = self.output / "failed-build"
        with self.assertRaisesRegex(stage.Rejected, "staged sources"):
            stage.build_lane(plan, build_root=self.root, output=output, checkout=self.checkout)
        receipt = json.loads((output / "build.json").read_bytes())
        self.assertEqual(receipt["result"], "failed")
        self.assertIn("staged sources", receipt["failure"])
        self.assertEqual(set(item.name for item in output.iterdir()), {"build.json"})

    def test_build_and_runner_require_selected_full_mode(self):
        baseline, plist, _ = self.fixture()
        compiler = self.file("compiler", b"must never be invoked", 0o500)
        executable = self.file("runner", b"must never be invoked", 0o500)
        sources = {}
        for relative in ("private/appservice/owner_steps_darwin.odin", "transport/owner/main_darwin.odin"):
            source = self.checkout / "tests/deskproof" / relative
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_bytes(b"staged source")
            sources[source] = stage.inspect_file(source)
        plan = stage.BuildPlan("owner", "1" * 40, "", compiler, baseline, plist, sources,
                               {}, (), {"appservice": self.file("predecessor.json")}, ())
        with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": "1"}):
            release_mode = stage.check_modes.tool()
        self.assertNotEqual(release_mode, "-o:none")

        for setting, selected, other in (("", "-o:none", release_mode), ("1", release_mode, "-o:none")):
            cases = {"selected": [selected], "other": [other],
                     "label": [selected.removeprefix("-o:")], "duplicate": [selected, selected]}
            with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": setting}):
                for name, modes in cases.items():
                    with self.subTest(release=setting, case=name):
                        receipt = self.file(f"runner-{setting}-{name}.json", stage.canonical({
                            "exitStatus": 0, "executable": executable.record(), "argv": [
                                str(compiler.path), "build", "replay", "-define:DESKPROOF_BOUND=true", *modes],
                        }))
                        runner = stage.Runner(executable, receipt, bound=True)
                        if name == "selected":
                            runner.check()
                        else:
                            with self.assertRaisesRegex(stage.Rejected, "runner build mode differs"):
                                runner.check()

                for name, failure in (("selected", "incomplete dependency plan"),
                                      ("other", "build mode differs"), ("label", "build mode differs")):
                    with self.subTest(release=setting, build_case=name):
                        mode = cases[name][0]
                        output = self.output / f"build-{setting}-{name}"
                        with self.assertRaisesRegex(stage.Rejected, failure):
                            stage.build_lane(replace(plan, mode=mode), build_root=self.root,
                                             output=output, checkout=self.checkout)
                        self.assertEqual({item.name for item in output.iterdir()}, {"build.json"})

    def history(self, **options):
        history = stage.History("case-a", "owner", 3, 1, (), self.file("owner.qnt"), "1" * 40, (),
                                self.file("input.itf.json", b"{}"), 1, "directed", "fixture",
                                "private", ("--seed=12345",), name="example_run")
        return replace(history, **options)

    def inventory(self, *items):
        generation = self.file("generation.json")
        approved = hashlib.sha256(stage.canonical(stage.Inventory.record(items, generation))).hexdigest()
        return stage.Inventory(items, approved, generation)

    def runner(self, script, *, bound=True, definition=None):
        executable = self.file("runner", script, 0o500)
        argv = ["/compiler", "build", "/checkout/replay", stage.check_modes.tool()]
        if definition is not None:
            argv.append(definition)
        elif bound:
            argv.append("-define:DESKPROOF_BOUND=true")
        receipt = self.file("runner.json", stage.canonical(
            {"executable": executable.record(), "exitStatus": 0, "argv": argv}))
        return stage.Runner(executable, receipt, bound)

    def test_inventory_rejects_aliases_and_wrong_approval(self):
        history = self.history()
        generation = self.file("generation.json")
        with self.assertRaisesRegex(stage.Rejected, "independent approval"):
            stage.Inventory([history], "00" * 32, generation)
        same_alias = replace(history, identity="case-b", name="another_run")
        with self.assertRaisesRegex(stage.Rejected, "trace alias"):
            stage.Inventory([history, same_alias], "00" * 32, generation)
        disjoint = replace(same_alias, trace=self.file("other.itf.json", b"{}"))
        entries = [history, disjoint]
        digest = stage.sha(stage.canonical(stage.Inventory.record(entries, generation)))
        self.assertEqual(stage.Inventory(entries, digest, generation).entry("case-b")[0], disjoint)

    def test_deadlines_and_start_identity(self):
        self.assertEqual(stage.budget_end(100, 2, ()), 40100)
        self.assertEqual(stage.budget_end(100, 2, ((1, 1000), (2, 300000))), 353100)
        with self.assertRaisesRegex(stage.Rejected, "overflow"):
            stage.budget_end((1 << 64) - 1, 1, ())
        with self.assertRaisesRegex(stage.Rejected, "expiry allowance"):
            stage.budget_end(0, 1, ((1, 1000), (1, 300000)))
        invalid = self.history(lane="handoff", start=4, operands=(0, 6))
        with self.assertRaisesRegex(stage.Rejected, "initial operands"):
            invalid.validate()
        replace(invalid, name=stage.INDEPENDENT).validate()

    def test_launch_and_projection_golden_bytes_observed_by_dummy_peer(self):
        history = self.history()
        mark = (1, 2, 3, 0o500)
        runner = stage.File(Path("/runner"), mark, 7, "11" * 32)
        companion = stage.File(Path("/peer"), mark, 9, "22" * 32)
        trace = stage.File(Path("/trace"), (1, 2, 3, 0o400), 2, "33" * 32)
        model = replace(history.model, sha256="44" * 32)
        history = replace(history, model=model, trace=trace)
        case = (4, 5, 6, 0o700)
        nonce = bytes(range(32))
        record, projection = stage.launch_bytes(
            history, nonce=nonce, inventory_sha="55" * 32, entry_sha="66" * 32,
            build_sha="77" * 32, runner=runner, companion=companion, worker=None,
            case_root=Path("/case"), case_pin=case, trace=trace, start_ms=1, end_ms=32001)
        pin = "000000000000000100000000000000020000000300008140"
        trace_pin = "000000000000000100000000000000020000000300008100"
        root_pin = "0000000000000004000000000000000500000006000041c0"
        timing = "00000000000000010000000000007d010000000000000000"
        hashes = "55" * 32 + "66" * 32 + "44" * 32 + "33" * 32 + "77" * 32
        runner_file = "000000072f72756e6e6572" + pin + "11" * 32
        peer_pin = pin + "22" * 32
        peer_file = "000000052f70656572" + peer_pin
        root_file = "000000052f63617365" + root_pin
        trace_file = "000000062f7472616365" + trace_pin + "0000000000000002"
        want_record = bytes.fromhex("4e44504c000101030100000001" + nonce.hex() + hashes +
                                    runner_file + peer_file + "00" * 60 + root_file + trace_file + timing)
        want_peer = bytes.fromhex("4e445050000101030100000001" + nonce.hex() +
                                  hashlib.sha256(want_record).hexdigest() + hashes +
                                  peer_pin + "00" * 56 + root_pin + timing)
        self.assertEqual(len(record), 473 + 7 + 5 + 5 + 6)
        self.assertEqual(len(projection), 397)
        self.assertEqual(record, want_record)
        self.assertEqual(projection, want_peer)
        public_record, absent = stage.launch_bytes(
            replace(history, route="public"), nonce=nonce, inventory_sha="55" * 32,
            entry_sha="66" * 32, build_sha="77" * 32, runner=runner, companion=None, worker=None,
            case_root=Path("/case"), case_pin=case, trace=trace, start_ms=1, end_ms=32001)
        self.assertEqual(public_record, bytes.fromhex(
            "4e44504c000101030100000001" + nonce.hex() + hashes + runner_file + "00" * 120 +
            root_file + trace_file + timing))
        self.assertIsNone(absent)
        worker = stage.File(Path("/noko"), (-1, 2, 3, 0o500), 9, "88" * 32)
        handoff, handoff_projection = stage.launch_bytes(
            replace(history, lane="handoff", waits=((1, 1000),)), nonce=nonce,
            inventory_sha="55" * 32, entry_sha="66" * 32, build_sha="77" * 32, runner=runner,
            companion=companion, worker=worker, case_root=Path("/case"), case_pin=case,
            trace=trace, start_ms=1, end_ms=39001)
        worker_pin = "00000000ffffffff00000000000000020000000300008140" + "88" * 32
        wait_timing = "000000000000000100000000000098590000000000001b58"
        want_handoff = bytes.fromhex(
            "4e44504c000102030100000001" + nonce.hex() + hashes + runner_file + peer_file +
            "000000052f6e6f6b6f" + worker_pin + root_file + trace_file + wait_timing)
        self.assertEqual(handoff, want_handoff)
        self.assertEqual(handoff_projection, bytes.fromhex(
            "4e445050000102030100000001" + nonce.hex() + hashlib.sha256(want_handoff).hexdigest() +
            hashes + peer_pin + worker_pin + root_pin + wait_timing))
        record_file = self.file("launch.bin", record)
        projection_file = self.file("projection.bin", projection)
        # An unrelated inheritable descriptor must not escape Popen's closed defaults.
        script = """
import os, sys
for fd, wanted in zip((9, 12), sys.argv[2:]):
    expected = bytes.fromhex(wanted)
    assert os.read(fd, len(expected) + 1) == expected
    assert os.read(fd, 1) == b''
try:
    os.fstat(int(sys.argv[1]))
except OSError:
    pass
else:
    raise RuntimeError('ambient descriptor')
"""
        with (stage.record_fd(record_file) as launch_fd,
              stage.record_fd(projection_file) as peer_fd):
            import fcntl
            ambient = fcntl.fcntl(launch_fd, fcntl.F_DUPFD, 30)
            try:
                os.set_inheritable(ambient, True)
                evidence = {}
                code = stage.supervise(
                    [Path(sys.executable).resolve(), "-I", "-B", "-c", script, ambient,
                     want_record.hex(), want_peer.hex()],
                    self.work, {}, stage.now_ms() + 8000, self.output, evidence,
                    {9: launch_fd, 12: peer_fd})
                self.assertEqual(code, 0, (self.output / "stderr.log").read_bytes())
                self.assertEqual(set(evidence["eof"]), {"stdout", "stderr"})
                self.assertFalse(evidence["forced"])
                self.assertEqual(os.lseek(launch_fd, 0, os.SEEK_CUR), len(record))
                self.assertEqual(os.lseek(peer_fd, 0, os.SEEK_CUR), len(projection))
            finally:
                os.close(ambient)

    def test_record_rejects_hardlink_and_same_length_drift(self):
        record = self.file("launch.bin", b"good")
        record.path.chmod(0o600)
        record.path.write_bytes(b"evil")
        record.path.chmod(0o400)
        with self.assertRaisesRegex(stage.Rejected, "digest changed"):
            with stage.record_fd(record):
                self.fail("wrong digest was inherited")
        link = self.inputs / "copy"
        os.link(record.path, link)
        with self.assertRaisesRegex(stage.Rejected, "link count"):
            with stage.record_fd(record):
                self.fail("multiply linked record was inherited")

    def test_run_history_retains_nonzero_exit_and_complete_logs(self):
        history = self.history(route="public")
        inventory = self.inventory(history)
        # Exercise a spaced interpreter path on every host. The shell preamble
        # is a Python docstring, so exec can reuse this file and keep the child PID.
        interpreter = self.inputs / "python interpreter"
        interpreter.symlink_to(Path(sys.executable).resolve())
        script = (
            '#!/bin/sh\n'
            '""":"\n'
            f'exec {shlex.quote(str(interpreter))} -I -B "$0" "$@"\n'
            '":"""\n'
        ).encode() + b"""
import os, sys
assert len(sys.argv) == 3 and sys.argv[1] == 'owner'
assert os.path.basename(sys.argv[0]) == 'runner'
assert os.read(9, 4) == b'NDPL'
assert open(sys.argv[2], 'rb').read() == b'{}'
assert os.environ['HOME'].endswith('/home')
assert os.environ['OTEL_SDK_DISABLED'] == 'true'
print('before exit', flush=True)
print('first difference', file=sys.stderr, flush=True)
raise SystemExit(7)
"""
        runner = self.runner(script)
        output = self.output / "case"
        with self.assertRaisesRegex(stage.Rejected, "exited 7"):
            stage.run_history(inventory, history.identity, runner=runner, output=output,
                              build_root=self.root, checkout=self.checkout)
        receipt = json.loads((output / "process.json").read_bytes())
        self.assertEqual(receipt["result"], "failed")
        self.assertEqual(receipt["process"]["exitStatus"], 7)
        self.assertEqual(set(receipt["process"]["eof"]), {"stdout", "stderr"})
        self.assertEqual(Path(receipt["process"]["stdout"]).read_bytes(), b"before exit\n")
        self.assertEqual(Path(receipt["process"]["stderr"]).read_bytes(), b"first difference\n")
        self.assertFalse(list(self.root.glob("run.*")))

    def test_wrong_bound_build_refused_before_launch(self):
        history = self.history(route="public")
        inventory = self.inventory(history)
        runner = self.runner(b"must never be executed", definition="-define:DESKPROOF_BOUND=false")
        output = self.output / "wrong-runner"
        with self.assertRaisesRegex(stage.Rejected, "binding definition"):
            stage.run_history(inventory, history.identity, runner=runner, output=output,
                              build_root=self.root, checkout=self.checkout)
        self.assertEqual({path.name for path in output.iterdir()}, {"process.json"})
        receipt = json.loads((output / "process.json").read_bytes())
        self.assertIsNone(receipt["process"]["exitStatus"])

    def test_exported_dependencies_reject_additions_and_duplicates(self):
        expected = {"source_files": {"odin/main.odin": "00" * 32}, "load_files": {}}
        source = str(self.work / "odin/main.odin")
        for name, members in (("exact", [source]), ("duplicate", [source, source]),
                              ("extra", [source, str(self.work / "odin/unapproved.odin")]),
                              ("omitted", [])):
            report = self.file(name, stage.canonical({"source_files": members, "load_files": []}))
            with self.subTest(name=name):
                if name == "exact":
                    stage._match_dependency_report(report.path, self.work, expected)
                else:
                    with self.assertRaisesRegex(stage.Rejected, "dependency set differs"):
                        stage._match_dependency_report(report.path, self.work, expected)

    def test_missing_exit_is_forced_and_reaped(self):
        evidence = {}
        with self.assertRaises((stage.Rejected, stage.subprocess.TimeoutExpired)):
            stage.supervise([Path(sys.executable).resolve(), "-I", "-B", "-c",
                             "import os; os.close(1); os.close(2); import time; time.sleep(60)"],
                            self.work, {}, stage.now_ms() + 2000, self.output, evidence)
        self.assertTrue(evidence["forced"])
        self.assertLess(evidence["exitStatus"], 0)
        self.assertTrue(Path(evidence["stdout"]).is_file())
        self.assertTrue(Path(evidence["stderr"]).is_file())
