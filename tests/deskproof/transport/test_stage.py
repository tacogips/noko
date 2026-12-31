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

MAX_GENERATION = (1 << 64) - 1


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

    def test_admission_matrix_and_wait_boundaries(self):
        from itertools import product

        base = self.history()
        for lane, schema, start, route in product(
                (*stage.LANES, "install", "overlap"), range(5), range(6), ("private", "public")):
            if lane == "handoff":
                allowed = ((schema == 1 and start == 1) or
                           (schema == 2 and 1 <= start <= 4 and route == "public") or
                           (schema == 3 and 1 <= start <= 4))
            elif lane in ("install", "overlap"):
                allowed = route == "public" and schema == 3 and start in (
                    (1,) if lane == "install" else (1, 2))
            else:
                allowed = schema == 3 and start in (1, 2)
            case = replace(base, lane=lane, schema=schema, start=start, route=route,
                           operands={2: (0, 0), 3: stage.SERIAL_START, 4: (0, 6)}.get(start, ())
                           if lane == "handoff" else (),
                           name=stage.INDEPENDENT if lane == "handoff" and start == 4 else base.name,
                           negative=("12" * 32, "word", 0, "first") if schema == 2 else ())
            with self.subTest(lane=lane, schema=schema, start=start, route=route):
                if allowed:
                    case.validate()
                else:
                    with self.assertRaises(stage.Rejected):
                        case.validate()
        for case in (replace(base, rows=True), replace(base, start=True),
                     replace(base, schema=True), replace(base, waits=((1, 1),)),
                     replace(base, lane="handoff", schema=2, route="public")):
            with self.assertRaises(stage.Rejected):
                case.validate()
        for waits in (((True, 1),), ((1, True),), ((MAX_GENERATION + 1, 1),),
                      ((1, 86_399_001),), ((1, 0),), ((1, 1), (2, 1))):
            with self.assertRaises(stage.Rejected):
                stage.wait_budget(1, waits)
        self.assertEqual(stage.wait_budget(1, ((MAX_GENERATION, 86_399_000),)), 86_405_000)
        for path in ("/", "//alias", "/dot/./x", "/dot/../x", "/empty//x", "/tail/", "/bad\0name",
                     "/" + "x" * 1023):
            with self.assertRaises(stage.Rejected):
                stage._path_bytes(path)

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


@unittest.skipUnless(sys.platform == "darwin", "Darwin descriptor ABI")
class NativeRoundTrip(unittest.TestCase):
    """One independently staged companion build set and real approved launches."""

    @classmethod
    def setUpClass(cls):
        import shutil

        cls.root = Path(tempfile.mkdtemp(prefix="deskproof native control.")).resolve()
        cls.checkout = cls.root / "checkout"
        cls.checkout.mkdir(mode=0o700)
        cls.output = cls.checkout / ".raven"
        cls.output.mkdir(mode=0o700)
        cls.work = cls.root / "work"
        cls.work.mkdir(mode=0o700)
        print(f"DESKPROOF CONTROL EVIDENCE {cls.output}", flush=True)
        tool = shutil.which("odin")
        if tool is None:
            raise RuntimeError("the pinned Darwin Odin compiler is required")
        cls.compiler = stage.inspect_file(Path(tool).resolve())
        control = stage.HERE / "control"
        link_sources = tuple(stage.HERE / "link" / name for name in (
            "entry_darwin.odin", "frame_darwin.odin", "process_darwin.odin",
            "report_darwin.odin", "session_darwin.odin",
        ))
        peer_main = control / "peer/main_darwin.odin"
        peer_test = control / "peer/entry_darwin_test.odin"
        checkout_main = control / "checkout/main_darwin.odin"
        # Odin's export lists parsed package files, including the imported link
        # test source in this executable build. Test selection does not filter it.
        checkout_sources = (checkout_main, *link_sources, stage.HERE / "link/frame_darwin_test.odin")
        source_pins = {path: stage.inspect_file(path) for path in (*checkout_sources, peer_main, peer_test)}
        cls.runner = cls.compile(
            "runner", checkout_main.parent, cls.output, ("-define:DESKPROOF_BOUND=true",),
            {path: source_pins[path] for path in checkout_sources})
        cls.runner = stage.Runner(*cls.runner, True)
        cls.builds = {}
        for lane in ("owner", "handoff", "approval"):
            parent = cls.output / f"build-{lane}"
            parent.mkdir(mode=0o700)
            staged = cls.root / "staged" / lane / "transport"
            staged_peer = staged / "control" / "peer"
            staged_peer.mkdir(mode=0o700, parents=True)
            (staged / "link").mkdir(mode=0o700)
            peer_sources = (*link_sources, peer_main)
            if lane == "approval":
                peer_sources = (*peer_sources, peer_test)
            sources = {}
            for path in peer_sources:
                copied = stage.copy(source_pins[path], staged / path.relative_to(stage.HERE))
                sources[copied.path] = copied
            worker = None
            worker_receipt = None
            flags = [f"-define:DESKPROOF_CONTROL_LANE={stage.LANES[lane]}"]
            if lane == "handoff":
                worker, worker_receipt = cls.compile("noko", staged_peer, parent,
                                                      (*flags, "-define:DESKPROOF_CONTROL_WORKER=true"), sources)
            if lane == "approval":
                flags.extend(("-build-mode:test", "-define:ODIN_TEST_NAMES=main.deskproof_session",
                              "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                              stage.native_tests.STATE_LOG))
            executable, compile_receipt = cls.compile("companion", staged_peer, parent, flags, sources)
            receipt = stage.write(parent / "build.json", stage.canonical({
                "result": "built", "lane": lane, "executable": executable.record(),
                "compile": compile_receipt.record(),
                "runner": {"executable": cls.runner.executable.record(), "receipt": cls.runner.receipt.record()},
                "worker": {"executable": worker.record(), "receipt": worker_receipt.record()} if worker else None,
            }))
            cls.builds[lane] = stage.Build(lane, executable, receipt, cls.runner, worker)

    @classmethod
    def compile(cls, name, package, parent, flags, sources):
        witness = parent / f"compile-{name}"
        witness.mkdir(mode=0o700)
        executable = parent / name
        dependencies = witness / "dependencies.json"
        argv = [cls.compiler.path, "build", package, *stage.VET, "-vet-nil-deref",
                "-vet-uninitialized", "-vet-atomic-access", stage.check_modes.tool(), *flags,
                f"-out:{executable}", "-export-dependencies:json", f"-export-dependencies-file:{dependencies}"]
        process = {}
        stage.verify(cls.compiler)
        for file in sources.values():
            stage.verify(file)
        with stage.workspace(cls.work) as scratch:
            env = stage.environment(scratch, build_tools=(cls.compiler.path.parent, "/usr/bin", "/bin"))
            code = stage.supervise(argv, witness, env, stage.now_ms() + 180000, witness, process)
        if code != 0:
            raise RuntimeError(f"control build exited {code}: {witness}")
        stage.verify(cls.compiler)
        dependency_file = stage.inspect_file(dependencies)
        names = json.loads(stage.read_pinned(dependency_file), object_pairs_hook=stage._unique_object)
        source_files = names["source_files"]
        observed = {(witness / path).resolve(strict=True) for path in source_files}
        if len(observed) != len(source_files):
            raise AssertionError("compiler dependency report contains source aliases")
        transport_members = {path for path in observed if path.is_relative_to(stage.ROOT) or
                             path.is_relative_to(cls.root)}
        missing = set(sources) - transport_members
        extra = transport_members - set(sources)
        if missing or extra:
            raise AssertionError(f"compiler control sources differ: missing={sorted(missing)}, extra={sorted(extra)}")
        resolved_inputs = {path: stage.inspect_file(path) for path in sorted(observed)}
        for path, file in sources.items():
            if resolved_inputs[path] != file:
                raise AssertionError(f"pinned control source changed: {path}")
        executable.chmod(0o500)
        binary = stage.inspect_file(executable, mode=0o500)
        receipt = stage.write(witness / "receipt.json", stage.canonical({
            "exitStatus": code, "argv": process["argv"], "process": process, "executable": binary.record(),
            "compiler": cls.compiler.record(), "sources": [file.record() for file in sources.values()],
            "dependencies": dependency_file.record(),
            "resolvedInputs": [file.record() for file in resolved_inputs.values()],
        }))
        return binary, receipt

    def prepare(self, name, lane="owner", route="private", scenario="clean"):
        inputs = self.output / f"input-{name}"
        inputs.mkdir(mode=0o700)
        model = stage.write(inputs / "control.model", b"deskproof native control v1\n")
        trace = stage.write(inputs / "control.itf.json", stage.canonical({
            "scenario": scenario, "states": ["init", "dispatch", "dispatch"],
        }))
        history = stage.History(name, lane, 3, 1, (), model, "1" * 40, (), trace, 3, "control",
                                "transport", route, ("--seed=12345",), name=name,
                                waits=((27, 5000 if scenario == "unreviewed-wait" else 1000),) if lane == "handoff" else ())
        generation = stage.write(inputs / "generation.json", stage.canonical({
            "history": history.record(), "runner": self.runner.receipt.record(),
            "companion": self.builds[lane].receipt.record() if route == "private" else None,
        }))
        approved = stage.sha(stage.canonical(stage.Inventory.record([history], generation)))
        inventory = stage.Inventory([history], approved, generation)
        output = self.output / name
        args = dict(runner=self.runner, output=output, checkout=self.checkout, build_root=self.work,
                    build=self.builds[lane] if route == "private" else None)
        return output, lambda: stage.run_history(inventory, name, **args)

    @staticmethod
    def observed(path):
        return path.read_text().splitlines()

    def test_native_records_and_order(self):
        for lane, route in (("owner", "private"), ("approval", "private"), ("handoff", "private"),
                            ("owner", "public")):
            with self.subTest(lane=lane, route=route):
                output, run = self.prepare(f"{lane}-{route}", lane, route)
                record = run()
                runner = self.observed(output / "stdout.log")
                launch = stage.sha((output / "launch.bin").read_bytes())
                self.assertEqual(launch, record["launch"]["sha256"])
                self.assertIn(f"CHECKOUT launch {launch}", runner)
                if route == "public":
                    self.assertEqual(runner[-1], "CHECKOUT public")
                    self.assertFalse((output / "projection.bin").exists())
                    self.assertFalse((output / "companion.log").exists())
                    continue
                projection = stage.sha((output / "projection.bin").read_bytes())
                self.assertEqual(projection, record["projection"]["sha256"])
                self.assertIn(f"CHECKOUT projection {projection}", runner)
                peer = self.observed(output / "companion.log")
                peer_err = self.observed(output / "companion.stderr.log")
                self.assertIn(f"PEER launch {launch}", peer)
                self.assertIn(f"PEER projection {projection}", peer_err)
                self.assertIn(f"PEER cwd {record['caseRoot']}", peer)
                self.assertEqual(set(record["caseChildren"]), {"home", "scratch", "config", "data", "state", "cache"})
                self.assertEqual(Path(record["trace"]["path"]).parent, output)
                self.assertNotEqual(Path(record["caseRoot"]), output)
                self.assertEqual([line for line in runner if line.startswith(
                    ("CHECKOUT send ", "CHECKOUT compare ", "CHECKOUT checkpoint "))],
                    [f"CHECKOUT {phase} {i}" for i in range(3) for phase in ("send", "compare", "checkpoint")])
                self.assertEqual([line for line in peer if line.startswith(
                    ("PEER request ", "PEER observed ", "PEER sent "))],
                    [event for row, value in enumerate((10, 13, 16)) for event in
                     (f"PEER request {row}", f"PEER observed {value}", f"PEER sent {row}")] +
                    ["PEER request EOF 3"])
                self.assertEqual([line for line in peer_err if line.startswith(("PEER reply ", "PEER closed "))],
                                 ["PEER reply 0", "PEER reply 1", "PEER reply 2", "PEER closed 3"])
                self.assertEqual(runner[-2:], ["CHECKOUT closed", "CHECKOUT completed"])
                self.assertEqual(record["companionExitStatus"], 0)
                report = json.loads((output / "companion.json").read_bytes())
                self.assertEqual(report["launchSha"], launch)
                for key in ("rawStatus", "exitStatus", "cleanupCount"):
                    self.assertIs(type(report[key]), int)
                    self.assertEqual(report[key], 0)
                self.assertEqual(report["cleanupErrors"], [])
                self.assertIsNone(report["firstError"])
                self.assertIsNone(report["firstCut"])
                self.assertEqual(stage.canonical(report["stdout"]), stage.canonical(record["companionLog"]))
                self.assertEqual(stage.canonical(report["stderr"]), stage.canonical(record["companionStderrLog"]))
                if lane == "approval":
                    self.assertIn("CHECKOUT approval service", runner)
                if lane == "handoff":
                    self.assertIn(f"PEER worker {self.builds[lane].worker.sha256}", peer_err)
                    self.assertEqual(record["endMs"] - record["startMs"], 55_000)
                    self.assertEqual(record["entryFile"]["sha256"], record["entry"])
                print(f"DESKPROOF ROUNDTRIP {lane} {route}", flush=True)

    def test_native_launch_refusals(self):
        original = stage.launch_bytes

        def change_byte(data, index, value=None):
            byte = data[index] ^ 1 if value is None else value
            return data[:index] + bytes([byte]) + data[index + 1:]

        def writable_runner(raw, peer):
            runner_path_length = int.from_bytes(raw[205:209], "big")
            mode_low_byte = 209 + runner_path_length + 23
            return change_byte(raw, mode_low_byte, 0xc0), peer  # 0100500 becomes 0100700.

        def worker_offset(raw):
            offset = 205
            for _ in range(2):
                offset += 60 + int.from_bytes(raw[offset:offset + 4], "big")
            return offset

        cases = (
            ("old-layout", "owner", lambda raw, peer: (b"NDLR" + raw[4:], peer), "identity Record"),
            ("trailing", "owner", lambda raw, peer: (raw + b"\0", peer), "identity Record"),
            ("truncated", "owner", lambda raw, peer: (raw[:-1], peer), "identity Record"),
            ("path-size", "owner", lambda raw, peer: (change_byte(raw, 205, 0xff), peer), "identity Record"),
            ("path-nul", "owner", lambda raw, peer: (change_byte(raw, 210, 0), peer), "identity Record"),
            ("selector", "owner", lambda raw, peer: (change_byte(raw, 7, 1), peer), "identity Record"),
            ("nonce", "owner", lambda raw, peer: (raw[:13] + bytes(32) + raw[45:], peer), "identity Record"),
            ("runner-mode", "owner", writable_runner, "identity Record"),
            ("trace-pin", "owner", lambda raw, peer: (change_byte(raw, len(raw)-41), peer), "bind Path"),
            ("budget", "owner", lambda raw, peer: (change_byte(raw, len(raw)-1), peer), "identity Record"),
            ("old-projection", "owner", lambda raw, peer: (raw, b"NDPI" + peer[4:]), "open Record"),
            ("projection-length", "owner", lambda raw, peer: (raw, peer + b"\0"), "open Record"),
            ("projection-identity", "owner", lambda raw, peer: (raw, change_byte(peer, 46)), "open Identity"),
            ("private-frozen", "handoff", lambda raw, peer: (change_byte(raw, 7, 2), peer), "identity Record"),
            ("partial-worker", "owner", lambda raw, peer: (change_byte(raw, worker_offset(raw) + 28), peer),
             "identity Record"),
            ("missing-worker", "handoff", None, "identity Record"),
        )
        for name, lane, mutation, marker in cases:
            with self.subTest(name=name):
                output, run = self.prepare(name, lane)

                def mutated(history, **fields):
                    raw, peer = original(history, **fields)
                    if mutation is not None:
                        return mutation(raw, peer)
                    worker = fields["worker"]
                    offset = worker_offset(raw)
                    return raw[:offset] + bytes(60) + raw[offset+60+len(os.fsencode(worker.path)):], peer

                with patch.object(stage, "launch_bytes", mutated), self.assertRaises(stage.Rejected):
                    run()
                self.assert_refused(output, marker)
                print(f"DESKPROOF PREFLIGHT REFUSAL {name}", flush=True)
        spawn = stage._spawn
        for name, marker in (("record-mode", "identity Record"), ("record-offset", "identity Record"),
                             ("case-child", "open Path")):
            with self.subTest(name=name):
                output, run = self.prepare(name)

                def fault(argv, cwd, env, records, cleanup):
                    if name == "record-mode":
                        os.fchmod(records[9], 0o600)
                    elif name == "record-offset":
                        os.lseek(records[9], 1, os.SEEK_SET)
                    else:
                        (Path(env["TMPDIR"]) / "case" / "home").chmod(0o750)
                    return spawn(argv, cwd, env, records, cleanup)

                with patch.object(stage, "_spawn", fault), self.assertRaises(stage.Rejected):
                    run()
                self.assert_refused(output, marker)
                print(f"DESKPROOF PREFLIGHT REFUSAL {name}", flush=True)

    def assert_refused(self, output, marker):
        error = (output / "stderr.log").read_text()
        self.assertIn("CHECKOUT reject " + marker, error)
        record = json.loads((output / "process.json").read_bytes())
        self.assertEqual(record["result"], "failed")
        self.assertEqual(record["process"]["exitStatus"], 1)
        self.assertNotIn("CHECKOUT send", (output / "stdout.log").read_text())
        if (output / "companion.log").exists():
            self.assertEqual((output / "companion.log").read_bytes(), b"")
            self.assertEqual((output / "companion.stderr.log").read_bytes(), b"")
            report = json.loads((output / "companion.json").read_bytes())
            self.assertEqual(report["pid"], 0)
            self.assertIsNone(report["rawStatus"])
            self.assertIsNone(report["exitStatus"])
            self.assertEqual(report["firstError"], marker.split()[-1])

    def test_native_post_spawn_refusals(self):
        for scenario, lane, first in (
            ("bad-reply", "owner", "Digest"), ("comparison", "owner", "Identity"),
            ("late-eof", "owner", "Timeout"), ("nonzero", "owner", "Exit"),
            ("timeout", "owner", "Timeout"), ("unreviewed-wait", "handoff", "Timeout"),
            ("missing-log", "owner", None),
            ("alias-log", "owner", None), ("replaced-log", "owner", None),
            ("incomplete-report", "owner", None), ("malformed-report", "owner", None),
            ("alias-report", "owner", None), ("extra-state", "approval", None),
        ):
            with self.subTest(scenario=scenario):
                output, run = self.prepare(scenario, lane, scenario=scenario)
                with self.assertRaises(stage.Rejected):
                    run()
                record = json.loads((output / "process.json").read_bytes())
                self.assertEqual(record["result"], "failed")
                self.assertTrue((output / "companion.json").is_file())
                if first:
                    report = json.loads((output / "companion.json").read_bytes())
                    self.assertEqual(report["firstError"], first)
                    self.assertTrue(report["reaped"])
                    self.assertFalse(report["uncertain"])
                    self.assertTrue(report["logsComplete"])
                    self.assertEqual(report["cleanupCount"], 0)
                    self.assertEqual(report["cleanupErrors"], [])
                    self.assertIn("companionLog", record)
                    self.assertIn("companionStderrLog", record)
                    if scenario in ("bad-reply", "comparison", "timeout", "unreviewed-wait"):
                        self.assertEqual(report["firstCut"]["row"], 1)
                        self.assertNotIn("CHECKOUT send 2", (output / "stdout.log").read_text())
                        self.assertNotIn("PEER request 2", (output / "companion.log").read_text())
                    if scenario == "unreviewed-wait":
                        self.assertNotIn("PEER request 1", (output / "companion.log").read_text())
                    if scenario == "nonzero":
                        self.assertEqual(report["exitStatus"], 7)
                        self.assertTrue(report["closedFrame"] and report["readerEOF"])
                else:
                    self.assertEqual(record["process"]["exitStatus"], 0)
                    if scenario == "alias-report":
                        self.assertNotIn("companionProcess", record)
                        self.assertTrue((output / "companion.json").samefile(output / "companion.original.json"))
                        self.assertTrue(any("unexpected file mode, owner or link count" in error
                                            for error in record["companionErrors"]))
                    else:
                        self.assertIn("companionProcess", record)
                    if scenario == "malformed-report":
                        self.assertEqual((output / "companion.json").read_bytes(), b'{"launchSha":')
                        self.assertIn("companion report missing observations", record["companionErrors"])
                print(f"DESKPROOF REFUSAL {scenario}", flush=True)
