"""Unit controls for the Desk replay plans and saved preflights."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
from io import StringIO
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import check


def report(name):
    return (f"Test #0 handoff.{name} changed state to Successful.\n"
            "Finished 1 test in 1ms. The test was successful.\n").encode()


class SavedHandoffTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.lane = self.root / "saved"
        shutil.copytree(check.HANDOFF / "testdata", self.lane)
        self.binary = self.root / "deskproof"
        self.binary.write_bytes(b"unit test placeholder")

    def plan(self, producer=check.PRODUCER, cases=check.CASES):
        return check.commands(self.binary, self.lane, producer, cases, "none")

    def test_plan_binds_each_saved_file_to_one_full_argv(self):
        plan = self.plan()
        self.assertEqual([c.argv for c in plan], [
            (str(self.binary), "handoff", str(self.lane / f"{name}.itf.json"))
            for name in ("enqueue", "full", "serial-ceiling")
        ])
        self.assertEqual([c.exit for c in plan], [0, 0, 1])
        self.assertEqual([c.inputs[1].sha256 for c in plan], list(check.PINS))
        self.assertEqual([c.mode for c in plan], ["none"] * 3)

    def test_plan_rejects_other_producers_and_wrong_case_multiplicity(self):
        first, second, third = check.CASES
        for producer, cases in (
            ("physicalSerialInit", check.CASES), (check.PRODUCER, (first, third, second)),
            (check.PRODUCER, (first, first, third)), (check.PRODUCER, (first, second)),
            (check.PRODUCER, (*check.CASES, third)),
            (check.PRODUCER, (check.Case(first.name, 4), second, third)),
        ):
            with self.subTest(producer=producer, cases=cases), self.assertRaises(ValueError):
                self.plan(producer, cases)

    def test_fixture_bytes_inventory_and_aliases(self):
        first = self.lane / "enqueue.itf.json"
        original = first.read_bytes()
        first.write_bytes(original.replace(b'"index":4', b'"index":3'))
        with self.assertRaisesRegex(ValueError, "bytes changed"):
            self.plan()
        first.unlink()
        with self.assertRaisesRegex(ValueError, "inventory"):
            self.plan()
        outside = self.root / first.name
        outside.write_bytes(original)
        first.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "canonical"):
            self.plan()
        first.unlink()
        first.hardlink_to(outside)
        with self.assertRaisesRegex(ValueError, "invalid evidence file"):
            self.plan()
        first.unlink()
        first.write_bytes(original)
        (self.lane / "extra.itf.json").write_bytes(original)
        with self.assertRaisesRegex(ValueError, "inventory"):
            self.plan()

    def test_pinned_envelope_still_requires_source_and_row_index(self):
        first = self.lane / "enqueue.itf.json"
        original = first.read_bytes()
        for old, new, reason in (
            (b"handoff.qnt", b"install.qnt", "invalid ITF source"),
            (b'"index":4', b'"index":3', "invalid ITF row index 4"),
        ):
            modified = original.replace(old, new)
            first.write_bytes(modified)
            pins = (hashlib.sha256(modified).hexdigest(), *check.PINS[1:])
            with self.subTest(reason=reason), patch.object(check, "PINS", pins):
                with self.assertRaisesRegex(ValueError, reason):
                    self.plan()

    def test_replay_verdict_uses_exact_status_streams_and_path(self):
        enqueue, _, serial = self.plan()
        success = b"deskproof handoff: 1 traces passed\n"
        path = str(self.lane / "serial-ceiling.itf.json")
        failed = (
            f'handoff trace="{path}" step=1 field=offer.publish.requested_serial '
            f"expected=72057594037927935 actual=1\ndeskproof handoff: failed trace 0 at {path}\n"
        ).encode()
        check.replay_verdict(enqueue, 0, success, b"")
        check.replay_verdict(serial, 1, b"", failed)
        for command, status, out, err in (
            (enqueue, 0, success * 2, b""), (enqueue, 0, success, b"unrelated error\n"),
            (enqueue, 0, success.replace(b"1", b"2"), b""), (enqueue, 0, b"", success),
            (serial, 2, b"", failed), (serial, 1, b"", b"generic error\n"),
            (serial, 0, success, b""), (serial, 1, failed, b""),
            (serial, 1, b"", failed.replace(b"trace 0", b"trace 1")),
            (serial, 1, b"", failed.replace(b"actual=1", b"actual=2")),
            (serial, 1, b"", failed.replace(b"serial-ceiling.itf.json", b"other.itf.json")),
            (serial, 1, b"", failed.splitlines(keepends=True)[0]), (serial, 1, b"", failed * 2),
            (serial, 1, b"", b"".join(reversed(failed.splitlines(keepends=True)))),
        ):
            with self.subTest(label=command.label, status=status, stdout=out, stderr=err):
                with self.assertRaises(ValueError):
                    check.replay_verdict(command, status, out, err)

    def test_native_controls_require_the_named_case_and_precise_differences(self):
        projection = "handoff_rejects_changed_projection_and_serial_divergence"
        differences = ("step=4 field=s.issued expected=1 actual=0",
                       "step=1 field=offer.publish.requested_serial expected=72057594037927935 actual=1")
        path = f'{self.root}/desk-handoff.a1B2c3/trace.itf.json'
        lines = [f'handoff trace="{path}" {row}\n'.encode() for row in differences]
        stderr = b"".join(lines)
        check.control_verdict(projection, differences, self.root, 0, report(projection), stderr)
        for out in (report("other_case"), report(projection) * 2, b"Finished 1 test in 1ms.\n"):
            with self.subTest(stdout=out), self.assertRaises(check.native_tests.Rejected):
                check.control_verdict(projection, differences, self.root, 0, out, stderr)
        for err in (lines[0], stderr * 2, b"".join(reversed(lines)),
                    stderr.replace(b"s.issued", b"trace.open"), stderr.replace(b"trace.itf", b"other.itf")):
            with self.subTest(stderr=err), self.assertRaises(ValueError):
                check.control_verdict(projection, differences, self.root, 0, report(projection), err)


class InvocationTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.replay = self.root / "tests/deskproof/replay"
        self.handoff = self.replay / "handoff"
        shutil.copytree(check.HANDOFF / "testdata", self.handoff / "testdata")
        self.odin = self.root / "odin"
        self.output = self.root / "logs"
        self.output.mkdir()
        self.scratch = self.root / "scratch"
        self.scratch.mkdir()
        self.static_inputs = (
            self.odin, self.replay / "main_darwin.odin", self.handoff / "replay_darwin.odin",
            self.handoff / "replay_darwin_test.odin", self.root / check.MODEL,
            self.root / "vendor/hako/lib/libhako_sqlite.a",
            *(self.root / path for path in check.PYTHON_INPUTS + check.FROZEN_LOADS),
        )
        for path in self.static_inputs:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"unit test placeholder")
        self.calls = []
        self.mutation = None

    def foreground(self, argv, cwd, env, timeout, log):
        self.calls.append((argv, env, log.name))
        self.assertEqual(env["OTEL_SDK_DISABLED"], "true")
        self.assertTrue(Path(env["HOME"]).is_relative_to(self.scratch))
        self.assertEqual(env["TMPDIR"], env["TMP"])
        self.assertEqual(env["TMPDIR"], env["TEMP"])
        self.assertEqual(cwd, self.root)
        if argv[1] == "build":
            binary = next(Path(arg.removeprefix("-out:")) for arg in argv if arg.startswith("-out:"))
            graph = next(Path(arg.split(":", 1)[1]) for arg in argv if arg.startswith("-export-dependencies-file:"))
            tests = "-build-mode:test" in argv
            source = self.handoff / "replay_darwin_test.odin" if tests else self.replay / "main_darwin.odin"
            loads = sorted(str(path) for path in (self.handoff / "testdata").iterdir()) if tests else []
            if tests:
                loads.extend(str(self.root / path) for path in check.FROZEN_LOADS)
            graph.write_text(json.dumps({
                "source_files": [str(source), str(self.handoff / "replay_darwin.odin")],
                "load_files": loads,
            }))
            binary.write_bytes(b"unit test placeholder")
            binary.chmod(0o700)
            return 0, b"", b""
        if argv[1] == "handoff":
            if self.mutation is not None:
                self.mutation.write_bytes(b"changed while running")
            if argv[2].endswith("/serial-ceiling.itf.json"):
                return 1, b"", (
                    f'handoff trace="{argv[2]}" step=1 field=offer.publish.requested_serial '
                    f"expected=72057594037927935 actual=1\ndeskproof handoff: failed trace 0 at {argv[2]}\n"
                ).encode()
            return 0, b"deskproof handoff: 1 traces passed\n", b""
        name = argv[1].removeprefix("-tests:handoff.")
        path = f'{env["TMPDIR"]}/desk-handoff.a1B2c3/trace.itf.json'
        differences = dict(check.CONTROLS)[name]
        return 0, report(name), b"".join(f'handoff trace="{path}" {row}\n'.encode() for row in differences)

    def preflight(self):
        with patch.multiple(check, ROOT=self.root, REPLAY=self.replay, HANDOFF=self.handoff,
                            foreground=self.foreground):
            check.preflight(self.odin, self.scratch, self.output, "none")

    def test_preflight_builds_parent_and_runs_exact_order_in_fresh_environments(self):
        self.preflight()
        calls = [argv for argv, _, _ in self.calls]
        self.assertEqual(calls[0][:3], (str(self.odin), "build", str(self.replay)))
        self.assertEqual(calls[1][:3], (str(self.odin), "build", str(self.handoff)))
        self.assertNotIn("-build-mode:test", calls[0])
        self.assertIn("-build-mode:test", calls[1])
        self.assertIn("-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", calls[1])
        self.assertEqual(calls[2:5], [
            (str(self.output / "deskproof"), "handoff", str(self.output / "saved" / f"{name}.itf.json"))
            for name in ("enqueue", "full", "serial-ceiling")
        ])
        self.assertEqual(calls[5:], [
            (str(self.output / "handoff-tests"), f"-tests:handoff.{name}") for name in (
                "handoff_public_enqueue_and_capacity",
                "handoff_rejects_changed_projection_and_serial_divergence",
                "handoff_itf_rejects_invalid_final_row",
                "handoff_physical_ceiling_uses_a_legal_initial_counter",
            )
        ])
        self.assertEqual(len({env["HOME"] for _, env, _ in self.calls}), 9)
        marks = dict(json.loads((self.output / "inputs.json").read_text()))
        for name in (
            "vendor/hako/lib/libhako_sqlite.a",
            "tests/deskproof/check.py", "tests/native_tests.py", "tests/proof_dispatch.py",
            "scripts/check_modes.py",
            "tests/deskproof/regressions/handoff/physicalInit/prefix.itf.json.baseline",
            "tests/deskproof/regressions/handoff/physicalSerialInit/prefix.itf.json.baseline",
        ):
            with self.subTest(name=name):
                path = self.root / name
                self.assertEqual(marks[str(path)]["sha256"], hashlib.sha256(path.read_bytes()).hexdigest())

    def test_preflight_refuses_input_drift_before_next_invocation(self):
        self.mutation = self.output / "saved/full.itf.json"
        with self.assertRaisesRegex(ValueError, "input changed"):
            self.preflight()
        self.assertEqual([label for _, _, label in self.calls],
                         ["deskproof-build", "handoff-tests-build", "enqueue"])

    def test_preflight_refuses_checkout_with_only_retired_archive(self):
        retired = self.root / "vendor/hako/.raven/libhako_sqlite.a"
        retired.parent.mkdir()
        linked = self.root / "vendor/hako/lib/libhako_sqlite.a"
        linked.rename(retired)
        with self.assertRaisesRegex(ValueError, rf"missing preflight input: {re.escape(str(linked))}"):
            self.preflight()
        linked.symlink_to(retired)
        with self.assertRaisesRegex(ValueError, rf"canonical absolute path: {re.escape(str(linked))}"):
            self.preflight()
        self.assertEqual(self.calls, [])

    def test_preflight_refuses_linked_archive_drift(self):
        linked = self.root / "vendor/hako/lib/libhako_sqlite.a"
        self.mutation = linked
        with self.assertRaisesRegex(ValueError, rf"input changed .*: {re.escape(str(linked))}"):
            self.preflight()
        self.assertEqual([label for _, _, label in self.calls],
                         ["deskproof-build", "handoff-tests-build", "enqueue"])

    def test_preflight_refuses_python_helper_drift(self):
        self.mutation = self.root / "tests/proof_dispatch.py"
        with self.assertRaisesRegex(ValueError, "input changed .*proof_dispatch.py"):
            self.preflight()
        self.assertEqual([label for _, _, label in self.calls],
                         ["deskproof-build", "handoff-tests-build", "enqueue"])

    def test_preflight_identifies_missing_frozen_input_before_build(self):
        missing = self.root / "tests/deskproof/regressions/handoff/physicalSerialInit/prefix.itf.json.baseline"
        missing.unlink()
        with self.assertRaisesRegex(ValueError, rf"missing preflight input: {re.escape(str(missing))}"):
            self.preflight()
        self.assertEqual(self.calls, [])

    def test_dependency_graph_rejects_missing_loads_and_duplicate_sources(self):
        graph = self.output / "dependency.json"
        source = self.static_inputs[3]
        fixture = self.handoff / "testdata/enqueue.itf.json"
        for sources, loads in (([source], []), ([source, source], [fixture])):
            graph.write_text(json.dumps({"source_files": list(map(str, sources)),
                                         "load_files": list(map(str, loads))}))
            with self.subTest(sources=sources, loads=loads), self.assertRaisesRegex(ValueError, "duplicate or missing"):
                check.dependency_closure(graph, (source,), (fixture,))


class OutputLocationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.root = self.base / "checkout"
        self.root.mkdir()
        self.slot = self.root / ".raven"
        self.raven = self.root / "bin/raven"
        self.raven.parent.mkdir()
        self.raven.touch(mode=0o700)
        self.odin = self.base / "odin"
        self.odin.touch(mode=0o700)
        self.store = self.base / "raven output"
        self.store.mkdir(mode=0o700)
        self.parent = self.store / "nested"
        self.parent.mkdir(mode=0o700)
        self.output = self.parent / "preflight"
        self.scratch = self.base / "scratch"
        self.scratch.mkdir(mode=0o700)
        self.env = {"HOME": str(self.base), "RAVEN_BUILD_ROOT": str(self.store), "IGNORED": "test"}

        self.enterContext(patch.dict(os.environ, self.env, clear=True))
        self.enterContext(patch.object(check, "ROOT", self.root))
        self.enterContext(patch.object(check.sys, "platform", "darwin"))
        self.discover = self.enterContext(patch.object(check.subprocess, "run"))
        self.discover.return_value.stdout = f"{self.store}\n".encode()
        self.preflight = self.enterContext(patch.object(check, "preflight", side_effect=self.record_preflight))
        self.calls = []

    def record_preflight(self, odin, scratch, output, mode):
        self.assertEqual(odin, self.odin)
        self.assertEqual(scratch.parent, self.scratch)
        self.assertEqual(output.stat().st_mode & 0o777, 0o700)
        self.assertEqual(mode, "none")
        self.calls.append(output)

    def run_main(self, output, expected=0):
        with redirect_stdout(StringIO()), redirect_stderr(StringIO()) as stderr:
            result = check.main(["saved-handoff", "--odin", str(self.odin), "--scratch-parent",
                                 str(self.scratch), "--output", str(output)])
        self.assertEqual(result, expected, stderr.getvalue())

    def assert_refused(self, output):
        self.run_main(output, expected=1)
        self.preflight.assert_not_called()

    def test_configured_root_admits_nested_output_with_symlinked_dot_raven(self):
        self.slot.symlink_to(self.store)
        with patch.dict(os.environ, {"RAVEN_OUTPUT_DIR": str(self.store)}):
            self.assert_refused(self.slot / "nested/alias")
            self.run_main(self.output)
        self.discover.assert_not_called()
        self.assertTrue(self.slot.is_symlink())
        self.assertEqual(self.calls, [self.output])
        self.assertEqual(json.loads((self.output / "preflight.json").read_text()), {
            "scope": "saved-handoff", "mode": "none", "exit": 0,
            "replays": [case.name for case in check.CASES],
            "controls": [name for name, _ in check.CONTROLS],
        })

    def test_project_query_admits_nested_output_without_dot_raven(self):
        self.run_main(self.output)
        self.discover.assert_called_once_with(
            (str(self.raven), "home", "--project", str(self.root)), cwd=self.root,
            env={"HOME": str(self.base), "RAVEN_BUILD_ROOT": str(self.store),
                 "PATH": "/usr/bin:/bin", "LC_ALL": "C"},
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, check=True, timeout=30,
        )
        self.assertFalse(self.slot.exists())
        self.assertEqual(self.calls, [self.output])

    def test_project_query_preserves_physical_dot_raven(self):
        self.slot.mkdir(mode=0o700)
        self.discover.return_value.stdout = f"{self.slot}\n".encode()
        output = self.slot / "preflight"
        self.run_main(output)
        self.assertEqual(self.calls, [output])

    def test_explicit_empty_relative_aliased_or_overlapping_root_is_refused(self):
        alias = self.base / "alias"
        alias.symlink_to(self.store)
        other_checkout_directory = self.root / "sources"
        other_checkout_directory.mkdir()
        for root in ("", "relative", alias, self.base, self.root, other_checkout_directory,
                     self.odin, str(self.store / "nested/..")):
            with self.subTest(root=root), patch.dict(os.environ, {"RAVEN_OUTPUT_DIR": str(root)}):
                self.assert_refused(self.output)
        self.discover.assert_not_called()
        self.assertFalse(self.output.exists())

    def test_output_must_be_canonical_new_and_disjoint_from_scratch(self):
        self.scratch = self.store / "scratch"
        self.scratch.mkdir(mode=0o700)
        alias = self.store / "alias"
        alias.symlink_to(self.parent)
        escape = self.store / "escape"
        escape.symlink_to(self.root)
        existing = self.parent / "existing"
        existing.mkdir()
        dangling = self.parent / "dangling"
        dangling.symlink_to(self.base / "missing")
        regular = self.parent / "file"
        regular.touch()
        with patch.dict(os.environ, {"RAVEN_OUTPUT_DIR": str(self.store)}):
            for output in (
                "", "relative", self.store, self.root / "new", self.scratch / "new", self.scratch,
                self.parent / "../traversal", f"{self.parent}/./dot", alias / "new", escape / "new",
                self.parent / "missing/new", existing, dangling, regular,
            ):
                with self.subTest(output=output):
                    self.assert_refused(output)
        self.assertEqual(set(self.parent.iterdir()), {existing, dangling, regular})
        self.assertEqual(list(self.scratch.iterdir()), [])
        self.assertFalse((self.root / "new").exists())
        self.assertFalse((self.store / "traversal").exists())

    def test_failed_or_malformed_project_query_is_refused(self):
        for reply in (b"", b"relative\n", b"\xff", f"{self.store}\n\n".encode(),
                      f"{self.store}/nested/..\n".encode()):
            with self.subTest(reply=reply):
                self.discover.return_value.stdout = reply
                self.assert_refused(self.output)
        for error in (subprocess.CalledProcessError(1, "raven"), subprocess.TimeoutExpired("raven", 30)):
            with self.subTest(error=error):
                self.discover.side_effect = error
                self.assert_refused(self.output)
        self.assertFalse(self.output.exists())

    def test_project_query_refuses_aliased_executable(self):
        self.raven.unlink()
        self.raven.symlink_to(self.odin)
        self.assert_refused(self.output)
        self.discover.assert_not_called()
        self.assertFalse(self.output.exists())


class SavedOverlap109Tests(unittest.TestCase):
    TRACES = (
        ("historical_109_min", 4, 1, 3, "3da7aa1ed85ce5add0c9998de51842c185148feaf1048956383aa2f3a7f559cf"),
        ("historical_109_min-pre", 3, 0, None, "f5ee4eb9b59e5d1f758a05fc79902c7761e68dcdcd2b85c6ee98042a2b78a0ea"),
        ("historical_109_prefix", 13, 1, 12, "66ec38f2b82f161ea9c78a83fe6362a82b9d6bfd72b3f43a5ba3d4b132b3f95e"),
        ("historical_109_prefix-pre", 12, 0, None, "65d43904d3f35557bb8bb03124f54fb271f463390e1d6b7ac45e96f809615cf1"),
    )
    CONTROL = "overlap.overlap_strict_109_prefix_and_minimum_keep_historical_failure"
    DIFFERENCE = "field=run.abstract_native_correspondence expected=Reserve actual=Stale"
    CONTROL_LOG = (
        f"Test #0 {CONTROL} changed state to Running.\n"
        f"overlap trace=native strict mutation step=12 {DIFFERENCE}\n"
        f"overlap trace=native strict mutation step=3 {DIFFERENCE}\n"
        "overlap trace=native strict mutation step=2 field=run.frozen expected=captured admission actual=0\n"
        f"Test #0 {CONTROL} changed state to Successful.\n"
        "Finished 1 test in 1ms. The test was successful.\n"
    ).encode()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        base = Path(temp.name).resolve()
        self.root = base / "checkout"
        self.store = base / "physical Raven output"
        self.scratch = base / "scratch"
        for path in (self.root, self.store, self.scratch):
            path.mkdir(mode=0o700)
        self.replay = self.root / "tests/deskproof/replay"
        self.overlap = self.replay / "overlap"
        self.baselines = self.root / check.OVERLAP_109
        shutil.copytree(check.ROOT / check.OVERLAP_109, self.baselines)
        self.model = self.root / check.OVERLAP_MODEL
        shutil.copyfile(check.ROOT / check.OVERLAP_MODEL, self.model)
        self.odin = base / "odin"
        self.archive = self.root / "vendor/hako/lib/libhako_sqlite.a"
        for path in (self.odin, self.archive, self.replay / "main_darwin.odin",
                     *(self.overlap / name for name in ("wire_darwin.odin", "replay_darwin.odin",
                                                        "strict_darwin_test.odin")),
                     *(self.root / name for name in check.PYTHON_INPUTS)):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"synthetic input")
        self.odin.chmod(0o700)
        self.receipt = self.baselines / "receipt.baseline"
        self.calls = []
        self.alter = lambda label, env, result: result
        (self.root / ".raven").symlink_to(self.store)
        self.enterContext(patch.dict(os.environ, {"RAVEN_OUTPUT_DIR": str(self.store)}, clear=True))
        self.enterContext(patch.multiple(check, ROOT=self.root, REPLAY=self.replay, foreground=self.foreground))
        self.enterContext(patch.object(check.sys, "platform", "darwin"))
        self.handoff = self.enterContext(patch.object(check, "preflight"))
        self.query = self.enterContext(patch.object(check.subprocess, "run",
                                                    side_effect=AssertionError("unexpected Raven query")))

    def foreground(self, argv, cwd, env, timeout, log):
        self.calls.append((argv, env, timeout, log.name))
        self.assertEqual(cwd, self.root)
        self.assertTrue(Path(env["HOME"]).is_relative_to(self.scratch))
        self.assertEqual(env["OTEL_SDK_DISABLED"], "true")
        if argv[1] == "build":
            binary = next(Path(flag[5:]) for flag in argv if flag.startswith("-out:"))
            graph = next(Path(flag.split(":", 1)[1]) for flag in argv if flag.startswith("-export-dependencies-file:"))
            tests = "-build-mode:test" in argv
            entry = self.overlap / "strict_darwin_test.odin" if tests else self.replay / "main_darwin.odin"
            graph.write_text(json.dumps({"source_files": list(map(str, (
                entry, self.overlap / "replay_darwin.odin", self.overlap / "wire_darwin.odin",
            ))), "load_files": []}))
            binary.write_bytes(b"synthetic binary")
            binary.chmod(0o700)
            result = (0, b"", b"")
        elif argv[1] == "overlap":
            self.assertEqual(len(argv), 3)
            path = Path(argv[2])
            name, rows, status, step, sha = next(item for item in self.TRACES if item[0] == log.name)
            self.assertEqual(path.name, f"{name}.itf.json")
            self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), sha)
            self.assertEqual(len(json.loads(path.read_bytes())["states"]), rows)
            result = (status, b"", (
                f"overlap trace={path} step={step} {self.DIFFERENCE}\n"
                f"deskproof overlap: failed trace 0 at {path}\n"
            ).encode()) if status else (0, b"deskproof overlap: 1 traces passed\n", b"")
        else:
            self.assertEqual(argv[1:], (f"-tests:{self.CONTROL}",))
            result = (0, b"", self.CONTROL_LOG)
        return self.alter(log.name, env, result)

    def run_main(self, expected=0, message=""):
        output = self.store / f"case-{len(list(self.store.iterdir()))}"
        self.calls.clear()
        with redirect_stdout(StringIO()), redirect_stderr(StringIO()) as stderr:
            status = check.main(["saved-overlap-109", "--odin", str(self.odin), "--scratch-parent",
                                 str(self.scratch), "--output", str(output)])
        self.assertEqual(status, expected, stderr.getvalue())
        self.assertIn(message, stderr.getvalue())
        self.assertEqual((output / "preflight.json").exists(), expected == 0)
        self.assertEqual(list(self.scratch.iterdir()), [])
        self.handoff.assert_not_called()
        self.query.assert_not_called()
        return output

    def test_scope_runs_four_exact_traces_and_the_standalone_conservation_control(self):
        output = self.run_main()
        argv, envs, timeouts, labels = zip(*self.calls, strict=True)
        self.assertEqual(labels, ("deskproof-build", "overlap-tests-build", *(case[0] for case in self.TRACES),
                                  self.CONTROL.split(".")[1]))
        self.assertEqual(timeouts, (300, 300, 60, 60, 60, 60, 60))
        self.assertEqual(len({env["HOME"] for env in envs}), 7)
        self.assertEqual(argv[0][:3], (str(self.odin), "build", str(self.replay)))
        self.assertEqual(argv[1][:3], (str(self.odin), "build", str(self.overlap)))
        self.assertIn("-o:none", argv[0])
        self.assertIn("-o:none", argv[1])
        self.assertIn("-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", argv[1])
        self.assertEqual(argv[2:6], tuple((str(output / "deskproof"), "overlap", str(output / "sim" / f"{name}.itf.json"))
                                         for name, *_ in self.TRACES))
        self.assertEqual(argv[6], (str(output / "overlap-tests"), f"-tests:{self.CONTROL}"))
        summary = json.loads((output / "preflight.json").read_bytes())
        self.assertEqual((summary["scope"], summary["mode"], summary["exit"]), ("saved-overlap-109", "none", 0))
        self.assertEqual(summary["controls"], [self.CONTROL])
        self.assertEqual(summary["replays"], [
            dict(trace=f"{name}.itf.json", rows=rows, exit=status, firstFailure=step, sha256=sha)
            for name, rows, status, step, sha in self.TRACES
        ])
        self.assertEqual(summary["missingOriginals"], [
            dict(case="original", rows=61, sha256="07a98633198cea665b4b8ed4602012f7db933e438e250db689217b45382d5e7a"),
            dict(case="current", rows=61, sha256="f658e29a7dd8b4ccd934eed0a6dd42e78ba7de8f114905461a50882b5b012cc4"),
        ])
        marks = dict(json.loads((output / "inputs.json").read_bytes()))
        for path in (self.receipt, self.model, self.archive, *self.baselines.glob("historical*"),
                     *(output / "sim").iterdir(), output / "deskproof.dependencies.json", output / "overlap-tests"):
            self.assertEqual(marks[str(path)]["sha256"], hashlib.sha256(path.read_bytes()).hexdigest())

    def test_rejects_changed_witness_model_or_receipt_before_build(self):
        for path, kind in ((self.baselines / "historical_109_min.baseline", "witness"),
                           (self.model, "model"), (self.receipt, "receipt")):
            with self.subTest(path=path):
                saved = path.read_bytes()
                path.write_bytes(saved + b" ")
                self.run_main(1, f"{kind} bytes changed")
                self.assertEqual(self.calls, [])
                path.write_bytes(saved)

    def test_rejects_attempt_to_add_unvalidated_full_history(self):
        (self.baselines / "original.itf.json").write_bytes(b"unvalidated external history")
        self.run_main(1, "unexpected ['original.itf.json']")
        self.assertEqual(self.calls, [])

    def test_requires_exact_row_count_even_with_a_matching_input_digest(self):
        path = self.baselines / "historical_109_min.baseline"
        doc = json.loads(path.read_bytes())
        doc["states"].pop()
        path.write_text(json.dumps(doc))
        receipt = json.loads(self.receipt.read_bytes())
        receipt["strict"]["attempts"]["minimum"]["sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
        self.receipt.write_text(json.dumps(receipt))
        with patch.object(check, "OVERLAP_RECEIPT_SHA", hashlib.sha256(self.receipt.read_bytes()).hexdigest()):
            self.run_main(1, "invalid ITF row count")
        self.assertEqual(self.calls, [])

    def test_requires_both_derived_predecessor_digests(self):
        saved = self.receipt.read_bytes()
        for key in ("minimum-pre", "prefix-pre"):
            with self.subTest(key=key):
                receipt = json.loads(saved)
                receipt["strict"]["attempts"][key]["sha256"] = "0" * 64
                self.receipt.write_text(json.dumps(receipt))
                with patch.object(check, "OVERLAP_RECEIPT_SHA", hashlib.sha256(self.receipt.read_bytes()).hexdigest()):
                    self.run_main(1, "predecessor bytes changed")
                self.assertEqual(self.calls, [])

    def test_rejects_wrong_replay_exit_stream_step_field_path_or_extra_line(self):
        for alter in (
            lambda code, out, err: (0, out, err),
            lambda code, out, err: (2, out, err),
            lambda code, out, err: (code, err, b""),
            lambda code, out, err: (code, out, err.replace(b"step=3", b"step=2")),
            lambda code, out, err: (code, out, err.replace(b"run.abstract_native_correspondence", b"run.frozen")),
            lambda code, out, err: (code, out, err.replace(b".itf.json", b"-pre.itf.json")),
            lambda code, out, err: (code, out, err + b"extra\n"),
        ):
            self.alter = lambda label, env, result: alter(*result) if label == "historical_109_min" else result
            self.run_main(1, "unexpected Desk replay exit or streams")
            self.assertEqual(len(self.calls), 3)
        self.alter = lambda label, env, result: (0, b"", result[1]) if label == "historical_109_min-pre" else result
        self.run_main(1, "unexpected Desk replay exit or streams: historical_109_min-pre")
        self.assertEqual(len(self.calls), 4)

    def test_rejects_wrong_native_control_name_or_missing_conservation_diagnostic(self):
        for bad in (self.CONTROL_LOG.replace(self.CONTROL.encode(), b"overlap.other"),
                    self.CONTROL_LOG.replace(b"step=2 field=run.frozen", b"step=2 field=other")):
            self.alter = lambda label, env, result: (0, b"", bad) if label == self.CONTROL.split(".")[1] else result
            self.run_main(1)
            self.assertEqual(len(self.calls), 7)

    def test_rejects_drift_and_unclosed_scratch_before_next_replay(self):
        def dirty_scratch(label, env, result):
            if label == "historical_109_min":
                (Path(env["TMPDIR"]) / "desk-overlap.leak").mkdir()
            return result

        self.alter = dirty_scratch
        self.run_main(1, "native scratch was not closed")
        self.assertEqual(len(self.calls), 3)

        def drift(label, env, result):
            if label == "historical_109_min":
                self.archive.write_bytes(b"changed during replay")
            return result

        self.alter = drift
        self.run_main(1, "preflight input changed during historical_109_min")
        self.assertEqual(len(self.calls), 3)


class SavedOverlapOriginalsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        base = Path(temp.name).resolve()
        self.root, self.store, self.scratch, self.external = (
            base / name for name in ("checkout", "output", "scratch", "external receipts")
        )
        for path in (self.root, self.store, self.scratch, self.external):
            path.mkdir(mode=0o700)
        self.replay = self.root / "tests/deskproof/replay"
        self.baselines = self.root / check.OVERLAP_109
        shutil.copytree(check.ROOT / check.OVERLAP_109, self.baselines)
        self.model = self.root / check.OVERLAP_MODEL
        shutil.copyfile(check.ROOT / check.OVERLAP_MODEL, self.model)
        self.odin = base / "odin"
        self.required = (self.replay / "main_darwin.odin", self.replay / "overlap/replay_darwin.odin",
                         self.replay / "overlap/wire_darwin.odin")
        for path in (self.odin, self.root / check.SQLITE, *self.required, *(self.root / n for n in check.PYTHON_INPUTS)):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"synthetic input")
        self.odin.chmod(0o700)
        self.receipt_path = self.baselines / "receipt.baseline"
        self.tracked = json.loads(self.receipt_path.read_bytes())
        self.traces = {}
        for case in ("original", "current"):
            trace = json.loads((self.baselines / "historical_109_prefix.baseline").read_bytes())
            trace["#meta"] = {"format": "ITF", "source": check.OVERLAP_MODEL, "status": "ok", "description": case}
            states = trace["states"]
            for index in range(13, 61):
                states.append({**states[12], "#meta": {"index": index}})
            self.traces[case] = trace
        self.paths = {case: (self.external / f"{case}.itf.json", self.external / f"{case}.manifest.json")
                      for case in self.traces}
        self.calls = []
        self.alter = lambda label, env, result: result
        self.enterContext(patch.dict(os.environ, {"RAVEN_OUTPUT_DIR": str(self.store)}, clear=True))
        self.enterContext(patch.multiple(check, ROOT=self.root, REPLAY=self.replay, foreground=self.foreground))
        self.enterContext(patch.object(check.sys, "platform", "darwin"))
        self.witness = self.enterContext(patch.object(check, "overlap_preflight"))
        self.handoff = self.enterContext(patch.object(check, "preflight"))
        self.query = self.enterContext(patch.object(check.subprocess, "run",
                                                    side_effect=AssertionError("unexpected Raven query")))

    @staticmethod
    def pin(data):
        return {"length": len(data), "sha256": hashlib.sha256(data).hexdigest()}

    def write_sources(self, change_manifest=lambda case, manifest: None):
        receipt = json.loads(json.dumps(self.tracked))
        traces = {case: json.dumps(trace).encode() for case, trace in self.traces.items()}
        size = max(map(len, traces.values()))
        pins = {}
        for case, (trace_path, manifest_path) in self.paths.items():
            # Pad synthetic traces so both pass the shared exact-length gate.
            trace = traces[case].ljust(size)
            trace_path.write_bytes(trace)
            pin = self.pin(trace)
            origin = receipt["origin109"]
            models = json.loads(json.dumps(origin["input"]))
            if case == "current":
                for path, sha in {**check.OVERLAP_CURRENT_MODEL_CHANGES, check.OVERLAP_MODEL: receipt["sha256"]}.items():
                    models[path]["sha256"] = sha
            inputs = {"argv": origin["argv"], "files": models, "raven": origin["raven"]}
            key = hashlib.sha256(json.dumps(inputs, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
            recorded = Path("/retained") / case
            products = [{"path": str(recorded / f"{index}.itf.json"), **pin} for index in range(1000)]
            manifest = {"key": key, "inputs": inputs, "result": "passed", "exit": 0, "processExit": 0,
                        "cleanup": "complete", "products": products,
                        "argv": origin["argv"][:-1] + [str(recorded / "{seq}.itf.json")]}
            change_manifest(case, manifest)
            data = json.dumps(manifest).encode()
            manifest_path.write_bytes(data)
            manifest_pin = self.pin(data)
            pins[case] = (manifest_pin["length"], manifest_pin["sha256"])
            receipt["strict"]["attempts"][case]["sha256"] = pin["sha256"]
            if case == "original":
                origin.update(key=key, receipt=manifest_pin)
                receipt["trace109"] = pin
            else:
                receipt["summaries"]["sim"]["producer"] = key
        data = json.dumps(receipt).encode()
        self.receipt_path.write_bytes(data)
        self.patches = dict(OVERLAP_GENERATION_PINS=pins, OVERLAP_RECEIPT_SHA=self.pin(data)["sha256"],
                            OVERLAP_ORIGINAL_BYTES=size)

    def foreground(self, argv, cwd, env, timeout, log):
        self.calls.append((argv, env, timeout, log.name))
        self.assertEqual(cwd, self.root)
        self.assertTrue(Path(env["HOME"]).is_relative_to(self.scratch))
        if argv[1] == "build":
            binary = next(Path(flag[5:]) for flag in argv if flag.startswith("-out:"))
            graph = next(Path(flag.split(":", 1)[1]) for flag in argv if flag.startswith("-export-dependencies-file:"))
            graph.write_text(json.dumps({"source_files": list(map(str, self.required)), "load_files": []}))
            binary.write_bytes(b"synthetic replay binary")
            binary.chmod(0o700)
            result = (0, b"", b"")
        else:
            self.assertEqual(len(argv), 3)
            self.assertEqual(argv[1], "overlap")
            path = Path(argv[2])
            self.assertEqual(path.parent.name, "sim")
            case = log.name.removeprefix("historical_109_")
            self.assertEqual(path.read_bytes(), self.paths[case][0].read_bytes())
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            result = (1, b"", (
                f"overlap trace={path} step=12 {SavedOverlap109Tests.DIFFERENCE}\n"
                f"deskproof overlap: failed trace 0 at {path}\n"
            ).encode())
        return self.alter(log.name, env, result)

    def run_main(self, expected=0, message="", args=None, scope="saved-overlap-109-originals"):
        output = self.store / f"case-{len(list(self.store.iterdir()))}"
        self.calls.clear()
        if args is None:
            args = [word for case, paths in self.paths.items()
                    for kind, path in zip(("trace", "manifest"), paths, strict=True)
                    for word in (f"--{case}-{kind}", str(path))]
        with patch.multiple(check, **self.patches), redirect_stdout(StringIO()), redirect_stderr(StringIO()) as stderr:
            status = check.main([scope, "--odin", str(self.odin), "--scratch-parent", str(self.scratch),
                                 "--output", str(output), *args])
        self.assertEqual(status, expected, stderr.getvalue())
        self.assertIn(message, stderr.getvalue())
        self.assertEqual((output / "preflight.json").exists(), expected == 0)
        self.assertEqual(list(self.scratch.iterdir()), [])
        self.witness.assert_not_called()
        self.handoff.assert_not_called()
        self.query.assert_not_called()
        return output

    def test_replays_both_explicit_external_sources_and_accounts_for_rows(self):
        self.write_sources()
        for path in self.external.iterdir():
            path.chmod(0o444)
        output = self.run_main()
        argv, environments, timeouts, labels = zip(*self.calls, strict=True)
        self.assertEqual(labels, ("deskproof-build", "historical_109_original", "historical_109_current"))
        self.assertEqual(timeouts, (300, 60, 60))
        self.assertEqual(len({env["HOME"] for env in environments}), 3)
        self.assertEqual(argv[0][:3], (str(self.odin), "build", str(self.replay)))
        self.assertIn("-o:none", argv[0])
        for command, label in zip(argv[1:], labels[1:], strict=True):
            self.assertEqual(command, (str(output / "deskproof"), "overlap", str(output / "sim" / f"{label}.itf.json")))
        summary = json.loads((output / "preflight.json").read_bytes())
        self.assertEqual((summary["scope"], summary["exit"], summary["oldNativeLogs"]),
                         ("saved-overlap-109-originals", 0, "missing"))
        self.assertEqual([row["case"] for row in summary["replays"]], ["original", "current"])
        for row, (case, (trace, manifest)) in zip(summary["replays"], self.paths.items(), strict=True):
            self.assertEqual(tuple(row[k] for k in ("rows", "exit", "firstFailure", "fullyComparedRows",
                                                   "failedRows", "unexecutedRows")), (61, 1, 12, 12, 1, 48))
            self.assertEqual(row["sha256"], self.pin(trace.read_bytes())["sha256"])
            self.assertEqual(row["generation"]["manifest"]["path"], str(manifest))
            self.assertEqual(row["generation"]["models"], json.loads(manifest.read_bytes())["inputs"]["files"])
        marks = dict(json.loads((output / "inputs.json").read_bytes()))
        for path in (*self.external.iterdir(), *(output / "sim").iterdir(), self.model, self.receipt_path):
            self.assertEqual(marks[str(path)]["sha256"], self.pin(path.read_bytes())["sha256"])

    def test_requires_all_paths_and_limits_them_to_this_scope(self):
        self.write_sources()
        args = ["--original-trace", str(self.paths["original"][0])]
        self.run_main(1, "both original and current", args=args)
        self.run_main(1, "paths require", args=args, scope="saved-overlap-109")
        self.assertEqual(self.calls, [])

    def test_rejects_swapped_cases_tampered_bytes_and_aliased_paths(self):
        self.write_sources()
        original, current = self.paths.values()
        self.paths.update(original=current, current=original)
        self.run_main(1, "manifest bytes changed: original")
        self.paths.update(original=(current[0], original[1]), current=(original[0], current[1]))
        self.run_main(1, "trace bytes changed: original")
        self.paths.update(original=original, current=current)
        for path in (*original, *current):
            with self.subTest(path=path):
                data = path.read_bytes()
                path.write_bytes(data[:-1] + (b" " if data[-1:] != b" " else b"}"))
                self.run_main(1, "bytes changed")
                path.write_bytes(data)
        manifest = original[1]
        real = self.external / "real.manifest.json"
        manifest.rename(real)
        manifest.symlink_to(real)
        self.run_main(1, "expected canonical absolute path")
        manifest.unlink()
        os.link(real, manifest)
        self.run_main(1, "invalid evidence file")
        manifest.unlink()
        real.rename(manifest)
        alias = self.external.parent / "link to receipts"
        alias.symlink_to(self.external, target_is_directory=True)
        self.paths["original"] = (original[0], alias / manifest.name)
        self.run_main(1, "expected canonical absolute path")
        self.paths["original"] = (original[0], current[1])
        self.run_main(1, "duplicate overlap original input paths")
        self.assertEqual(self.calls, [])

    def test_rejects_resealed_wrong_manifest_origin_and_product(self):
        def wrong_model(manifest):
            manifest["inputs"]["files"][check.OVERLAP_MODEL]["sha256"] = "0" * 64

        def wrong_raven(manifest):
            manifest["inputs"]["raven"] = "0" * 40

        # For model and Raven mutations reseal the input key in both manifest and receipt,
        # so those comparisons have to reject independently of the recomputed key.
        for edit, reason in (
            (wrong_model, "generation models"), (wrong_raven, "generation models"),
            (lambda m: m.update(key="0" * 64), "generation key"),
            (lambda m: m.update(processExit=1), "unsuccessful overlap generation"),
            (lambda m: m["argv"].__setitem__(-1, "/other/{seq}.itf.json"), "product binding"),
            (lambda m: m["products"][109].update(sha256="0" * 64), "product binding"),
            (lambda m: m["products"].__setitem__(110, m["products"][109]), "expected one"),
        ):
            with self.subTest(reason=reason):
                def alter(case, manifest):
                    if case == "current":
                        edit(manifest)
                        if edit in (wrong_model, wrong_raven):
                            manifest["key"] = hashlib.sha256(json.dumps(
                                manifest["inputs"], sort_keys=True, separators=(",", ":")).encode()).hexdigest()

                self.write_sources(alter)
                if edit in (wrong_model, wrong_raven):
                    receipt = json.loads(self.receipt_path.read_bytes())
                    receipt["summaries"]["sim"]["producer"] = json.loads(self.paths["current"][1].read_bytes())["key"]
                    data = json.dumps(receipt).encode()
                    self.receipt_path.write_bytes(data)
                    self.patches["OVERLAP_RECEIPT_SHA"] = self.pin(data)["sha256"]
                self.run_main(1, reason)
                self.assertEqual(self.calls, [])

    def test_rejects_resealed_wrong_rows_indices_variables_and_states(self):
        for alter, reason in (
            (lambda t: t["states"].pop(), "row count"),
            (lambda t: t["states"][60]["#meta"].update(index=59), "row index 60"),
            (lambda t: t["vars"].__setitem__(0, "wrong"), "ITF variables"),
            (lambda t: t["states"][12].update(raceSeen=0), "tracked prefix"),
            (lambda t: t["states"][60].update(raceSeen=0), "states disagree"),
        ):
            with self.subTest(reason=reason):
                saved = json.dumps(self.traces["current"])
                alter(self.traces["current"])
                self.write_sources()
                self.traces["current"] = json.loads(saved)
                self.run_main(1, reason)
                self.assertEqual(self.calls, [])

    def test_requires_exact_native_failure_and_closed_scratch(self):
        self.write_sources()
        for modify in (
            lambda status, out, err: (0, out, err),
            lambda status, out, err: (2, out, err),
            lambda status, out, err: (status, b"unexpected stdout", err),
            lambda status, out, err: (status, out, err.replace(b"step=12", b"step=13")),
            lambda status, out, err: (status, out, err.replace(b"expected=Reserve", b"expected=Stale")),
            lambda status, out, err: (status, out, err.replace(b"original.itf", b"current.itf")),
            lambda status, out, err: (status, out, err + b"extra\n"),
        ):
            self.alter = lambda label, env, result: modify(*result) if label == "historical_109_original" else result
            self.run_main(1, "unexpected Desk replay exit or streams")
            self.assertEqual(len(self.calls), 2)

        def dirty_scratch(label, env, result):
            if label == "historical_109_original":
                (Path(env["TMPDIR"]) / "leak").mkdir()
            return result

        self.alter = dirty_scratch
        self.run_main(1, "native scratch was not closed")
        self.assertEqual(len(self.calls), 2)

    def test_rejects_external_and_staged_drift_before_next_replay(self):
        for target in ("external", "staged"):
            self.write_sources()

            def drift(label, env, result):
                if label == "historical_109_original":
                    if target == "external":
                        path = self.paths["current"][1]
                    else:
                        path = Path(self.calls[-1][0][2]).with_name("historical_109_current.itf.json")
                    path.write_bytes(b"changed during replay")
                return result

            self.alter = drift
            self.run_main(1, "evidence changed")
            self.assertEqual(len(self.calls), 2)


class DirectedTests(unittest.TestCase):
    # Written separately from the adapter's plan to catch schema and total drift.
    LANES = {
        "owner": (52, 629, ("s", "last")),
        "handoff": (69, 1081, ("s", "last", "dispatched", "history")),
        "overlap": (16, 134, ("c", "last", "frozen", "frozenAdmission", "fullSeen", "raceSeen", "lockedWriter")),
        "approval": (39, 204, ("s", "last", "dispatched")),
        "custody": (25, 293, ("s", "last", "dispatched")),
        "install": (13, 228, ("s", "last")),
    }

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.binary = self.root / "deskproof"
        self.binary.write_bytes(b"synthetic replay executable")

    def lane(self, model):
        lane = self.root / model
        lane.mkdir()
        pins = []
        for name, rows in check.directed_cases(model):
            variables = self.LANES[model][2]
            path = lane / f"{name}.itf.json"
            doc = {
                "#meta": {"format": "ITF", "source": f"tests/deskproof/{model}.qnt", "status": "ok"},
                "vars": variables,
                "states": [{"#meta": {"index": index}, **dict.fromkeys(variables, name)}
                           for index in range(rows)],
            }
            path.write_text(json.dumps(doc))
            pins.append(self.pin(path))
        return lane, tuple(pins)

    def pin(self, path):
        return check.evidence.Input(path, hashlib.sha256(path.read_bytes()).hexdigest())

    def test_literal_cases_cover_current_positive_declarations_and_reviewed_totals(self):
        self.assertEqual(set(check._DIRECTED), set(self.LANES))
        for model, (count, rows, _) in self.LANES.items():
            with self.subTest(model=model):
                path = check.HERE / f"{model}.qnt"
                names = re.findall(r"^  run (\w+_run) =", path.read_text(), re.M)
                cases = check.directed_cases(model)
                self.assertEqual([name for name, _ in cases], names)
                self.assertEqual(len(set(names)), count)
                self.assertEqual(sum(length for _, length in cases), rows)
        overlap = check.directed_cases("overlap")
        self.assertEqual(sum(rows for _, rows in overlap[:11]), 103)
        self.assertEqual(overlap[11:], (
            ("physical_109_prefix_run", 13), ("equal_a_run", 4), ("repeated_b_run", 5),
            ("captured_b_run", 4), ("fresh_b_after_refusal_run", 5),
        ))

    def test_directed_command_binds_exact_lane_inputs_and_verdict_in_both_modes(self):
        for model, (count, _, _) in self.LANES.items():
            lane, pins = self.lane(model)
            for mode in ("none", "speed"):
                with self.subTest(model=model, mode=mode):
                    command = check.directed_command(self.binary, lane, model, pins, mode)
                    self.assertEqual(command, check.evidence.Command(
                        f"{model}-directed", (str(self.binary), model, *(str(pin.path) for pin in pins)),
                        check.ROOT, (), (self.binary, *pins), 180, mode=mode, select=r".*",
                        lines=(f"deskproof {model}: {count} traces passed",),
                    ))
                    expected = f"deskproof {model}: {count} traces passed\n".encode()
                    check.replay_verdict(command, 0, expected, b"")
                    with self.assertRaises(ValueError):
                        check.replay_verdict(command, 0, expected, b"unexpected diagnostic")

    def test_directed_command_identifies_removed_and_extra_cases(self):
        lane, pins = self.lane("overlap")
        missing = pins[-1].path
        missing.rename(lane / "historical_109_min.itf.json")
        with self.assertRaisesRegex(ValueError, f"missing .*{missing.name}.*unexpected .*historical_109_min"):
            check.directed_command(self.binary, lane, "overlap", pins, "none")

    def test_directed_command_refuses_missing_reordered_or_duplicate_pins(self):
        lane, pins = self.lane("handoff")
        for selection, reason in (
            (pins[:-1], f"missing .*{pins[-1].path.name}"),
            ((*pins[1:], pins[0]), "wrong ordered"),
            ((*pins, pins[-1]), "wrong ordered"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(ValueError, reason):
                check.directed_command(self.binary, lane, "handoff", selection, "none")

    def test_directed_command_refuses_equal_length_substitution_against_receipt(self):
        lane, pins = self.lane("handoff")
        # prepared_loss_run and competing_reserve_run each have 16 rows.
        pins[1].path.write_bytes(pins[2].path.read_bytes())
        with self.assertRaisesRegex(ValueError, "bytes changed: .*prepared_loss_run.itf.json"):
            check.directed_command(self.binary, lane, "handoff", pins, "none")

    def test_directed_command_refuses_resealed_wrong_rows_source_schema_and_index(self):
        lane, pins = self.lane("custody")
        path = pins[1].path  # missing_top_run has 96 rows, including initialization.
        original = path.read_bytes()
        cases = (
            ("row count", lambda doc: doc["states"].pop()),
            ("source", lambda doc: doc["#meta"].update(source="tests/deskproof/approval.qnt")),
            ("variables", lambda doc: doc["vars"].remove("dispatched")),
            ("row index 95", lambda doc: doc["states"][-1]["#meta"].update(index=94)),
        )
        for reason, update in cases:
            doc = json.loads(original)
            update(doc)
            path.write_text(json.dumps(doc))
            with self.subTest(reason=reason), self.assertRaisesRegex(ValueError, f"missing_top_run.*{reason}"):
                check.directed_command(self.binary, lane, "custody", (pins[0], self.pin(path), *pins[2:]), "none")

    def test_directed_command_refuses_aliases_even_with_correct_bytes(self):
        lane, pins = self.lane("install")
        path = pins[0].path
        alias = self.root / path.name
        path.rename(alias)
        path.symlink_to(alias)
        with self.assertRaisesRegex(ValueError, "canonical"):
            check.directed_command(self.binary, lane, "install", pins, "none")
        path.unlink()
        path.hardlink_to(alias)
        with self.assertRaisesRegex(ValueError, "invalid evidence file"):
            check.directed_command(self.binary, lane, "install", pins, "none")

    def test_directed_command_refuses_unknown_model_and_invalid_mode(self):
        lane, pins = self.lane("install")
        with self.assertRaisesRegex(ValueError, "unknown Desk directed model"):
            check.directed_command(self.binary, lane, "historical-109", pins, "none")
        with self.assertRaisesRegex(ValueError, "invalid Odin mode"):
            check.directed_command(self.binary, lane, "install", pins, "fast")


if __name__ == "__main__":
    unittest.main()
