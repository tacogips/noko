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


class OverlapCorpusTests(unittest.TestCase):
    ORDER = ("2.itf.json", "1.itf.json", "0.itf.json")
    FAILURE = 12

    @staticmethod
    def row(index, op, target, arg=0):
        return {
            "#meta": {"index": index}, "lockedWriter": False,
            "c": "independent prediction ignores the projection", "frozen": None,
            "frozenAdmission": None, "fullSeen": False, "raceSeen": False,
            "last": {"op": op, "target": {"#bigint": str(target)}, "arg": {"#bigint": str(arg)},
                     "policy": "Unused", "writer": "Unused"},
        }

    @classmethod
    def history(cls, actions):
        return [cls.row(i, *action) for i, action in enumerate([("init", 0), *actions])]

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.root, self.store, self.scratch, self.products = (
            root / part for part in ("checkout", "output", "scratch", "products")
        )
        for path in (self.root, self.store, self.scratch, self.products):
            path.mkdir(mode=0o700)
        self.replay = self.root / "tests/deskproof/replay"
        self.required = (self.replay / "main_darwin.odin", self.replay / "overlap/replay_darwin.odin",
                         self.replay / "overlap/wire_darwin.odin")
        self.odin = root / "fake-odin"
        self.manifest, self.plan = root / "manifest.json", root / "plan.json"
        self.model = self.root / check.OVERLAP_MODEL
        self.receipt = self.root / check.OVERLAP_109 / "receipt.baseline"
        for path in (self.odin, self.model, self.root / check.SQLITE, *self.required,
                     *(self.root / name for name in check.PYTHON_INPUTS),
                     *(self.receipt.parent / name for name in check.OVERLAP_BASELINES)):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"synthetic input")
        self.odin.chmod(0o700)
        self.calls = []
        self.alter = lambda label, env, result: result
        self.timeout_label = None
        self.interrupt_label = None
        self.enterContext(patch.dict(os.environ, {"RAVEN_OUTPUT_DIR": str(self.store)}, clear=True))
        self.enterContext(patch.multiple(check, ROOT=self.root, REPLAY=self.replay))
        self.enterContext(patch.object(check.sys, "platform", "darwin"))
        self.enterContext(patch.object(check.subprocess, "Popen", side_effect=self.fake_child))
        self.kill = self.enterContext(patch.object(check.os, "killpg"))
        self.query = self.enterContext(patch.object(check.subprocess, "run",
                                                    side_effect=AssertionError("unexpected Raven query")))
        self.write_inputs()

    @staticmethod
    def pin(data):
        return {"length": len(data), "sha256": hashlib.sha256(data).hexdigest()}

    def write_inputs(self, trace_edit=None, manifest_edit=None, ledger_edit=None, plan_edit=None, sim_edit=None,
                     *, order=None, failures=("1.itf.json",), producer_plan=False, plan_encoding=None):
        order = self.ORDER if order is None else order
        names = tuple(f"{index}.itf.json" for index in range(len(order)))
        self.failures = set(failures)
        traces = {}
        words = {}
        for name in order:
            actions = [("Run", 1, 0)] + [("Cancel", 4)] * 59
            if name in self.failures:
                actions = ([("freezeTwo", 1), ("Reload", 2)] + [("Cancel", 4)] * 9
                           + [("Run", 1, 1)] + [("Cancel", 4)] * 48)
            words[name] = [["init", 0, 0], *[list(action) if len(action) == 3 else [*action, 0]
                                            for action in actions]]
            trace = {"#meta": {"format": "ITF", "source": check.OVERLAP_MODEL, "status": "ok"},
                     "vars": list(check._DIRECTED_VARS["overlap"]), "states": self.history(actions)}
            if trace_edit and name == "2.itf.json":
                trace_edit(trace)
            traces[name] = json.dumps(trace).encode()
        # Swapping products should reach the digest comparison after the size check.
        size = max(map(len, traces.values()))
        pins = {}
        for name, trace in traces.items():
            data = trace.ljust(size)
            (self.products / name).write_bytes(data)
            pins[name] = self.pin(data)
        model_sha = self.pin(self.model.read_bytes())["sha256"]
        # Current-only accounting uses the sim producer and needs no original key.
        original = {"argv": ["quint", "run", check.OVERLAP_MODEL, "--out-itf", "{output}/{seq}.itf.json"],
                    "input": {check.OVERLAP_MODEL: {"sha256": model_sha}}, "raven": "a" * 40}
        inputs = {"argv": original["argv"], "files": original["input"], "raven": original["raven"]}
        key = self.pin(json.dumps(inputs, sort_keys=True, separators=(",", ":")).encode())["sha256"]
        manifest = {"key": key, "inputs": json.loads(json.dumps(inputs)), "result": "passed",
                    "exit": 0, "processExit": 0, "cleanup": "complete",
                    "argv": original["argv"][:-1] + ["/retained/products/{seq}.itf.json"],
                    "products": [{"path": f"/retained/products/{name}", **pins[name]} for name in order]}
        if manifest_edit:
            manifest_edit(manifest)
        manifest_data = json.dumps(manifest).encode()
        self.manifest.write_bytes(manifest_data)
        strict_exe = self.pin(b"archived synthetic runner")
        if producer_plan:
            files = []
            for name in names:
                first = self.FAILURE if name in self.failures else None
                runs = [[1, "Reserve", "Reserve", "Reserve"]] if first is None else [[first, "Reserve", "Reserve", "Stale"]]
                files.append({"input": {"path": f"{check.OVERLAP_SIM_PARENT}/{name}", **pins[name]},
                              "prior": {"path": f"{check.OVERLAP_PRIOR_PARENT}/{name}", **pins[name]},
                              "first": first, "runs": runs, "word": words[name]})
            plan = {"model": {"path": check.OVERLAP_MODEL, **self.pin(self.model.read_bytes())},
                    "commit": "b" * 40, "exe": {"path": "/retained/deskproof", **strict_exe},
                    "producer": [[key, {"path": check.OVERLAP_RESULT_PATH, **self.pin(manifest_data)}]],
                    "mode": "sim", "files": files}
        else:
            plan = {"argv": ["/retained/deskproof", "overlap", *(f"/retained/sim/{name}" for name in order)]}
        if plan_edit:
            plan_edit(plan)
        plan_data = json.dumps(plan).encode() if plan_encoding is None else plan_encoding(plan)
        self.plan.write_bytes(plan_data)
        negatives = [[index, self.FAILURE, pins[name]["sha256"]]
                     for index, name in enumerate(names) if name in self.failures]
        failed = len(negatives)
        passed = len(names) - failed
        counts = {"passed": passed, "completeRows": 61 * passed + self.FAILURE * failed,
                  "failures": failed, "suffix": (60 - self.FAILURE) * failed}
        if ledger_edit:
            ledger_edit(negatives)
        sim = {"producer": key, "firstUnfilteredExit": 1, "plan": self.pin(plan_data),
               "counts": counts, "negative": negatives}
        if sim_edit:
            sim_edit(sim)
        receipt = {
            "source": check.OVERLAP_MODEL, "sha256": model_sha, "origin109": original,
            "strict": {"executable": strict_exe,
                       "attempts": {case: {"sha256": pins["1.itf.json"]["sha256"]}
                                    for case in ("current", "original")}},
            "summaries": {"sim": sim},
        }
        receipt_data = json.dumps(receipt).encode()
        self.receipt.write_bytes(receipt_data)
        manifest_pin, plan_pin = self.pin(manifest_data), self.pin(plan_data)
        self.patches = dict(OVERLAP_CORPUS_SIZE=len(names), OVERLAP_CORPUS_KEY=key, OVERLAP_BATCH_TRACE="1.itf.json",
                            OVERLAP_BATCH_ORDINAL=1, OVERLAP_BATCH_MODEL_BYTES=self.model.stat().st_size,
                            OVERLAP_CORPUS_COUNTS=counts, OVERLAP_ORIGINAL_BYTES=pins["1.itf.json"]["length"],
                            OVERLAP_GENERATION_PINS={**check.OVERLAP_GENERATION_PINS,
                                                     "current": (manifest_pin["length"], manifest_pin["sha256"])},
                            OVERLAP_BATCH_PIN=(plan_pin["length"], plan_pin["sha256"]),
                            OVERLAP_RECEIPT_SHA=self.pin(receipt_data)["sha256"])

    def fake_child(self, argv, *, cwd, env, stdin, stdout, stderr, process_group):
        self.assertEqual((cwd, stdin, process_group), (self.root, subprocess.DEVNULL, 0))
        self.assertTrue(Path(env["HOME"]).is_relative_to(self.scratch))
        if argv[1] == "build":
            label = "deskproof-build"
            binary = next(Path(arg.removeprefix("-out:")) for arg in argv if arg.startswith("-out:"))
            graph = next(Path(arg.split(":", 1)[1]) for arg in argv if arg.startswith("-export-dependencies-file:"))
            graph.write_text(json.dumps({"source_files": list(map(str, self.required)), "load_files": []}))
            binary.write_bytes(b"synthetic runner")
            binary.chmod(0o700)
            result = (0, b"", b"")
        else:
            self.assertEqual(argv[1], "overlap")
            paths = tuple(map(Path, argv[2:]))
            for path in paths:
                self.assertEqual(path.parent.name, "sim")
                self.assertEqual(path.read_bytes(), (self.products / path.name).read_bytes())
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            label = "init-batch" if len(paths) > 1 else f"init-{paths[0].name.split('.')[0]}"
            expected_failures = [path for path in paths if path.name in self.failures]
            if expected_failures:
                path = expected_failures[0]
                result = (1, b"", (f"overlap trace={path} step=12 {SavedOverlap109Tests.DIFFERENCE}\n"
                                    f"deskproof overlap: failed trace {paths.index(path)} at {path}\n").encode())
            else:
                result = (0, b"deskproof overlap: 1 traces passed\n", b"")
        self.calls.append((label, argv, env["HOME"]))
        status, out, err = self.alter(label, env, result)
        stdout.write(out)
        stderr.write(err)
        timed_out = label == self.timeout_label
        case = self

        class Child:
            pid = 123

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

            def wait(self, timeout=None):
                if timeout is not None:
                    case.assertEqual(timeout, 300 if label == "deskproof-build" else 60)
                    if timed_out:
                        raise subprocess.TimeoutExpired(argv, timeout)
                    if label == case.interrupt_label:
                        raise KeyboardInterrupt
                return -9 if timed_out or label == case.interrupt_label else status

        return Child()

    def run_accounting(self, expected=0, message="", scope=check.OVERLAP_ACCOUNTING, args=None):
        self.calls.clear()
        output = self.store / f"case-{len(list(self.store.iterdir()))}"
        if args is None:
            args = ["--current-manifest", str(self.manifest), "--products", str(self.products)]
            if scope == check.OVERLAP_ACCOUNTING:
                args += ["--batch-plan", str(self.plan)]
        with (patch.multiple(check, **self.patches), redirect_stdout(StringIO()) as stdout,
              redirect_stderr(StringIO()) as stderr):
            status = check.main([scope, "--odin", str(self.odin), "--scratch-parent", str(self.scratch),
                                 "--output", str(output), *args])
        self.assertEqual(status, expected, stderr.getvalue())
        self.assertIn(message, stderr.getvalue())
        self.assertEqual((output / "preflight.json").exists(), expected == 0)
        self.assertEqual(list(self.scratch.iterdir()), [])
        self.assertNotIn("preflight passed", stdout.getvalue())
        if scope == check.OVERLAP_ISOLATED:
            message_stream = stderr.getvalue() if expected else stdout.getvalue()
            for text in ("diagnostic", "Batch was not run", "Original evidence is unverified",
                         "Durable claim failed", "Strict gate remains open"):
                self.assertIn(text, message_stream)
        self.query.assert_not_called()
        return output

    def test_predicts_from_choices_and_the_initial_selection(self):
        freeze, a, b, frozen, fresh = ("freezeTwo", 1), ("Reload", 1), ("Reload", 2), ("Run", 1, 1), ("Run", 1)
        for actions, expected in (
            ([freeze, b, frozen], 3), ([freeze, a, frozen], None), ([b, freeze, frozen], None),
            ([freeze, b, a, frozen], None), ([freeze, b, fresh], None), ([fresh], None),
        ):
            with self.subTest(actions=actions):
                self.assertEqual(check.predict_overlap_failure(self.history(actions)), expected)
        for actions, reason in (
            ([frozen], "illegal first overlap Run"), ([freeze, freeze, frozen], "second overlap freeze"),
            ([("invented", 1), fresh], "illegal overlap action"), ([("Reload", 3), fresh], "illegal overlap action"),
            ([b, ("probe", 1), fresh], "illegal overlap probe"), ([freeze, b], "missing overlap Run"),
            ([fresh, ("Settle", 1, 3)], "illegal overlap action"),
        ):
            with self.subTest(actions=actions), self.assertRaisesRegex(check.evidence.Rejected, reason):
                check.predict_overlap_failure(self.history(actions))

    def test_records_batch_order_and_each_isolated_result_in_separate_scratch(self):
        output = self.run_accounting()
        labels, argv, homes = zip(*self.calls, strict=True)
        self.assertEqual(labels, ("deskproof-build", "init-batch", "init-0", "init-1", "init-2"))
        self.assertEqual(len(set(homes)), 5)
        self.assertEqual(argv[1], (str(output / "deskproof"), "overlap",
                                  *(str(output / "sim" / name) for name in self.ORDER)))
        summary = json.loads((output / "preflight.json").read_text())
        self.assertEqual((summary["strictGate"], summary["durableClaim"]), ("open", "failed"))
        self.assertEqual(summary["batch"]["position"], 1)
        self.assertEqual(summary["counts"], {"passed": 2, "completeRows": 134, "failures": 1, "suffix": 48})
        files = summary["replays"]
        for index, (row, expected) in enumerate(zip(files, ((61, 0, 0), (12, 1, 48), (61, 0, 0)), strict=True)):
            path = output / f"init-{index}"
            self.assertEqual(row, json.loads((path / "accounting.json").read_text()))
            self.assertEqual(row["index"], index)
            self.assertEqual(row["sha256"], self.pin((self.products / row["trace"]).read_bytes())["sha256"])
            self.assertEqual(tuple(row[k] for k in ("fullyComparedRows", "failedRows", "unexecutedRows")), expected)
            self.assertEqual(row["observed"], row["predicted"])
            process = json.loads(Path(row["process"]).read_text())
            self.assertEqual((process["state"], process["exit"]), ("exited", row["observed"]["exit"]))
            self.assertTrue(Path(process["stdout"]).is_file())
            self.assertTrue(Path(process["stderr"]).is_file())
        self.assertEqual(files[0]["sha256"], files[2]["sha256"])

    def test_requires_original_plan_and_limits_corpus_options_to_new_scope(self):
        self.plan.unlink()
        self.run_accounting(1, "original overlap batch plan unavailable")
        self.run_accounting(1, "original batch plan are required", args=[])
        self.run_accounting(1, "products and batch plan paths require", scope="saved-handoff",
                            args=["--products", str(self.products), "--batch-plan", str(self.plan)])
        self.assertEqual(self.calls, [])
        for edit, reason in (
            (lambda p: p.pop("argv"), "no supported batch argv"),
            (lambda p: p["argv"].__setitem__(2, p["argv"][3]), "wrong original overlap batch operands"),
        ):
            self.write_inputs(plan_edit=edit)
            self.run_accounting(1, reason)
            self.assertEqual(self.calls, [])
        self.plan.write_text("substitute data")
        self.run_accounting(1, "batch plan bytes changed")
        self.assertEqual(self.calls, [])

    def test_rejects_inventory_alias_swapped_products_and_changed_bytes(self):
        a, b = self.products / "0.itf.json", self.products / "1.itf.json"
        first, second = a.read_bytes(), b.read_bytes()
        a.write_bytes(second)
        b.write_bytes(first)
        self.run_accounting(1, "product bytes")
        a.write_bytes(first)
        b.write_bytes(second)
        a.unlink()
        self.run_accounting(1, "wrong Desk inventory")
        a.symlink_to(self.products / "2.itf.json")
        self.run_accounting(1, "expected canonical absolute path")
        a.unlink()
        os.link(self.products / "2.itf.json", a)
        self.run_accounting(1, "invalid evidence file")
        a.unlink()
        a.write_bytes(first)
        extra = self.products / "extra.itf.json"
        extra.write_bytes(first)
        self.run_accounting(1, "wrong Desk inventory")
        extra.unlink()
        a.write_bytes(first.replace(b"Unused", b"unused", 1))
        self.run_accounting(1, "product bytes changed")
        self.assertEqual(self.calls, [])

    def test_refuses_resealed_wrong_generation_start_and_rows(self):
        for edit, reason in (
            (lambda m: m.update(key="0" * 64), "generation key"),
            (lambda m: m["inputs"]["files"][check.OVERLAP_MODEL].update(sha256="0" * 64), "generation key"),
            (lambda m: m.update(cleanup="missing"), "unsuccessful overlap generation"),
            (lambda m: m["products"][2].update(length=1), "invalid evidence file"),
            (lambda m: m["products"].__setitem__(2, m["products"][0]), "duplicate overlap product"),
        ):
            with self.subTest(reason=reason):
                self.write_inputs(manifest_edit=edit)
                self.run_accounting(1, reason)
                self.assertEqual(self.calls, [])
        for edit, reason in (
            (lambda t: t["#meta"].update(source="wrong.qnt"), "ITF source"),
            (lambda t: t["states"][60].update(lockedWriter=True), "wrong overlap corpus start"),
            (lambda t: t["states"].pop(), "ITF row count"),
            (lambda t: t["states"][60]["#meta"].update(index=59), "ITF row index"),
            (lambda t: t["vars"].pop(), "ITF variables"),
        ):
            with self.subTest(reason=reason):
                self.write_inputs(trace_edit=edit)
                self.run_accounting(1, reason)
                self.assertEqual(self.calls, [])

    def test_refuses_missing_malformed_or_mismatched_generation_keys(self):
        for option, field in (("manifest_edit", "key"), ("sim_edit", "producer")):
            for value in (None, 123, "not-a-digest", "0" * 64):
                with self.subTest(field=field, value=value):
                    def edit(document):
                        if value is None:
                            document.pop(field)
                        else:
                            document[field] = value

                    self.write_inputs(**{option: edit})
                    self.run_accounting(1, "generation key")
                    self.assertEqual(self.calls, [])

    def test_refuses_missing_added_or_shifted_receipt_failure(self):
        for edit in (lambda rows: rows.clear(), lambda rows: rows.append([0, 12, "0" * 64]),
                     lambda rows: rows[0].__setitem__(1, 13)):
            self.write_inputs(ledger_edit=edit)
            self.run_accounting(1, "predictions disagree with the receipt")
            self.assertEqual(self.calls, [])

    def test_rejects_wrong_batch_and_individual_streams_or_exits(self):
        for label, alter in (
            ("init-batch", lambda s, o, e: (s, o, e.replace(b"failed trace 1", b"failed trace 0"))),
            ("init-1", lambda s, o, e: (0, b"deskproof overlap: 1 traces passed\n", b"")),
            ("init-1", lambda s, o, e: (2, o, e)),
            ("init-1", lambda s, o, e: (s, o, e.replace(b"step=12", b"step=13"))),
            ("init-1", lambda s, o, e: (s, o, e.replace(b"run.abstract_native_correspondence", b"run.frozen"))),
            ("init-1", lambda s, o, e: (s, e, o)),
            ("init-1", lambda s, o, e: (s, o, e + b"extra\n")),
            ("init-0", lambda s, o, e: (s, o, b"extra\n")),
        ):
            with self.subTest(label=label, alter=alter):
                self.alter = lambda current, env, result: alter(*result) if current == label else result
                output = self.run_accounting(1, f"unexpected Desk replay exit or streams: {label}")
                self.assertEqual(self.calls[-1][0], label)
                self.assertTrue((output / label / "process.json").is_file())

    def test_rejects_timeout_scratch_leak_and_input_drift(self):
        self.timeout_label = "init-1"
        output = self.run_accounting(1, "no terminal verdict")
        self.assertEqual(self.calls[-1][0], "init-1")
        process = json.loads((output / "init-1/process.json").read_text())
        self.assertEqual((process["state"], process["exit"]), ("timeout", -9))
        self.kill.assert_called_once_with(123, check.signal.SIGKILL)
        self.timeout_label = None

        def leak(label, env, result):
            if label == "init-batch":
                (Path(env["TMPDIR"]) / "leak").mkdir()
            return result

        self.alter = leak
        self.run_accounting(1, "native scratch was not closed")
        self.assertEqual(self.calls[-1][0], "init-batch")

        def drift(label, env, result):
            if label == "init-1":
                path = Path(self.calls[-1][1][2])
                path.write_bytes(b"changed during replay")
            return result

        self.alter = drift
        self.run_accounting(1, "evidence changed")
        self.assertEqual(self.calls[-1][0], "init-1")

    def test_files_only_plan_sorts_recorded_paths_before_numeric_singles(self):
        import check_modes

        order = tuple(f"{index}.itf.json" for index in range(10, -1, -1))
        self.write_inputs(order=order, producer_plan=True)
        with patch.dict(os.environ, ODIN_CHECK_RELEASE="1"):
            output = self.run_accounting()
        labels = [label for label, _, _ in self.calls]
        self.assertEqual(labels, ["deskproof-build", "init-batch", *(f"init-{i}" for i in range(11))])
        expected_flag, = check_modes.given(("-o:speed",))
        self.assertEqual(tuple(arg for arg in self.calls[0][1] if arg.startswith("-o:")), (expected_flag,))
        self.assertEqual(tuple(Path(path).name for path in self.calls[1][1][2:]),
                         tuple(f"{index}.itf.json" for index in (0, 1, 10, *range(2, 10))))
        summary = json.loads((output / "preflight.json").read_text())
        self.assertEqual(summary["batch"]["position"], 1)
        self.assertIn(b"failed trace 1 at ", (output / "init-batch/stderr.log").read_bytes())
        self.assertIn(b"failed trace 0 at ", (output / "init-1/stderr.log").read_bytes())
        self.assertFalse((output / "derived-order.json").exists())

    def test_derived_order_matches_decimal_prefix_tree_for_every_name(self):
        def walk(index):
            yield index
            if 0 < index < 100:
                for digit in range(10):
                    yield from walk(index * 10 + digit)

        expected = tuple(index for digit in range(10) for index in walk(digit))
        products = {f"{index}.itf.json": {"length": index + 1, "sha256": f"{index:064x}"}
                    for index in reversed(range(1000))}
        self.assertEqual(expected[:13], (0, 1, 10, *range(100, 110)))
        self.assertEqual((len(expected), len(set(expected))), (1000, 1000))
        for parent in (check.OVERLAP_SIM_PARENT, "/unverified/sim"):
            derived = check.derive_sim_order(products, parent)
            self.assertIsInstance(derived, check.DerivedOrder)
            self.assertNotIsInstance(derived, check.PinnedBatch)
            self.assertEqual(tuple((entry.index, entry.recorded_path, entry.length, entry.sha256)
                                   for entry in derived.entries),
                             tuple((index, f"{parent}/{index}.itf.json", index + 1, f"{index:064x}")
                                   for index in expected))

    def test_refuses_resealed_malformed_or_unbound_files_only_plan(self):
        for edit, reason in (
            (lambda p: p.update(argv=[]), "no supported batch argv or producer shape"),
            (lambda p: p.pop("files"), "no supported batch argv or producer shape"),
            (lambda p: p.update(mode="physicalInit"), "plan mode or commit"),
            (lambda p: p.update(commit="short"), "plan mode or commit"),
            (lambda p: p["model"].update(path="/retired/overlap.qnt"), "wrong overlap plan model"),
            (lambda p: p["model"].update(length=True), "model descriptor"),
            (lambda p: p["exe"].update(path="/retained/../deskproof"), "recorded overlap executable"),
            (lambda p: p["exe"].update(sha256="0" * 64), "wrong overlap plan executable"),
            (lambda p: p["producer"].extend(p["producer"]), "wrong overlap plan producer"),
            (lambda p: p["producer"][0].__setitem__(0, "0" * 64), "wrong overlap plan producer"),
            (lambda p: p["producer"][0][1].update(path="/other/result.json"), "wrong overlap plan producer result"),
            (lambda p: p["producer"][0][1].update(length=2), "wrong overlap plan producer result"),
            (lambda p: p["files"].pop(), "plan file inventory"),
            (lambda p: p["files"][0].update(extra=True), "plan file entry"),
            (lambda p: p["files"].__setitem__(0, p["files"][1]), "input or prior path"),
            (lambda p: p["files"].reverse(), "input or prior path"),
            (lambda p: p["files"][0]["input"].update(path="/another/sim/0.itf.json"), "input or prior path"),
            (lambda p: p["files"][0]["prior"].update(path="/another/sim/0.itf.json"), "input or prior path"),
            (lambda p: p["files"][0]["input"].update(sha256="0" * 64), "plan product binding"),
            (lambda p: p["files"][1]["prior"].update(sha256="0" * 64), "plan prior witness binding"),
            (lambda p: p["files"][1].update(first=True), "invalid overlap plan first"),
            (lambda p: p["files"][1].update(first=13), "plan first disagrees with Run entries"),
            (lambda p: p["files"][0]["runs"][0].__setitem__(0, True), "invalid overlap plan Run"),
            (lambda p: p["files"][0]["runs"][0].__setitem__(0, 2), "invalid overlap plan Run"),
            (lambda p: p["files"][0]["runs"][0].__setitem__(1, "None"), "invalid overlap plan Run"),
            (lambda p: p["files"][0]["word"][-1].__setitem__(2, False), "invalid overlap plan word"),
            (lambda p: p["files"][0]["word"][-1].__setitem__(1, 5), "illegal overlap action"),
        ):
            with self.subTest(reason=reason, edit=edit):
                self.write_inputs(producer_plan=True, plan_edit=edit)
                self.run_accounting(1, reason)
                self.assertEqual(self.calls, [])
        for encoding, reason in (
            (lambda p: b'{"mode":"sim",' + json.dumps(p).encode()[1:], "duplicate JSON key"),
            (lambda p: b'{"files":', "Expecting value"),
        ):
            self.write_inputs(producer_plan=True, plan_encoding=encoding)
            self.run_accounting(1, reason)
            self.assertEqual(self.calls, [])
        self.write_inputs(producer_plan=True)
        original = self.plan.read_bytes()
        self.plan.write_bytes(original.replace(b'"commit": "b', b'"commit":"b'))
        self.run_accounting(1, "batch plan bytes changed")
        self.assertEqual(self.calls, [])
        self.plan.write_bytes(original.replace(b'"commit": "b', b'"commit": "c'))
        self.run_accounting(1, "batch plan bytes changed")
        self.assertEqual(self.calls, [])

    def test_rejects_plan_predictions_word_and_batch_position_before_build(self):
        def change_first(plan):
            entry = plan["files"][1]
            entry["first"] = None
            entry["runs"][0][-1] = "Reserve"

        self.write_inputs(producer_plan=True, plan_edit=change_first)
        self.run_accounting(1, "plan first disagrees with staged prediction")
        self.assertEqual(self.calls, [])
        self.write_inputs(producer_plan=True, plan_edit=lambda p: p["files"][0]["word"][-1].__setitem__(1, 3))
        self.run_accounting(1, "plan word disagrees with staged actions")
        self.assertEqual(self.calls, [])
        self.write_inputs(producer_plan=True, failures=("0.itf.json", "1.itf.json"))
        self.run_accounting(1, "wrong first failure in original overlap batch order")
        self.assertEqual(self.calls, [])
        self.write_inputs(producer_plan=True, sim_edit=lambda sim: sim.update(firstUnfilteredExit=True))
        self.run_accounting(1, "wrong first failure in original overlap batch order")
        self.assertEqual(self.calls, [])
        self.write_inputs(producer_plan=True)
        self.patches["OVERLAP_BATCH_ORDINAL"] = 0
        self.run_accounting(1, "wrong first failure ordinal")
        self.assertEqual(self.calls, [])

    def test_isolated_scope_runs_all_1000_numeric_singles_and_seals_derived_evidence(self):
        def remove_batch_fields(sim):
            del sim["plan"], sim["firstUnfilteredExit"]

        self.write_inputs(order=tuple(f"{index}.itf.json" for index in reversed(range(1000))),
                          failures=("33.itf.json", "109.itf.json"), sim_edit=remove_batch_fields)
        self.plan.unlink()
        output = self.run_accounting(scope=check.OVERLAP_ISOLATED)
        labels, argv, homes = zip(*self.calls, strict=True)
        self.assertEqual(labels, ("deskproof-build", *(f"init-{index}" for index in range(1000))))
        self.assertEqual(len(set(homes)), 1001)
        self.assertEqual(argv[1:], tuple((str(output / "deskproof"), "overlap", str(output / "sim" / f"{i}.itf.json"))
                                        for i in range(1000)))
        self.assertFalse((output / "init-batch").exists())
        summary = json.loads((output / "preflight.json").read_text())
        self.assertEqual(summary["scope"], "saved-overlap-init-isolated")
        self.assertEqual({key: summary[key] for key in check.ISOLATED_STATUS},
                         {"diagnosticOnly": True, "batchExecuted": False, "originalEvidence": "unverified",
                          "strictGate": "open", "durableClaim": "failed"})
        self.assertNotIn("batch", summary)
        self.assertEqual(summary["counts"], {"passed": 998, "completeRows": 60902, "failures": 2, "suffix": 96})
        self.assertEqual(len(summary["replays"]), 1000)
        for index, row in enumerate(summary["replays"]):
            log = output / f"init-{index}"
            self.assertEqual(row, json.loads((log / "accounting.json").read_text()))
            self.assertEqual(row["source"]["path"], str(self.products / row["trace"]))
            self.assertEqual(row["staged"]["path"], str(output / "sim" / row["trace"]))
            self.assertEqual(row["observed"], row["predicted"])
            self.assertEqual(json.loads((log / "process.json").read_text())["state"], "exited")
        for index in (33, 109):
            self.assertIn(b"failed trace 0 at ", (output / f"init-{index}/stderr.log").read_bytes())
        order = json.loads((output / "derived-order.json").read_text())
        self.assertEqual((order["kind"], order["observed"]), ("derived", False))
        self.assertEqual(order["provenance"]["historicalPaths"], "transcribed, unverified")
        self.assertEqual(order["predictedStop"], {"ordinal": 12, "index": 109, "trace": "109.itf.json",
                                                  "firstFailure": 12})
        self.assertEqual([entry["index"] for entry in order["entries"][:13]], [0, 1, 10, *range(100, 110)])
        self.assertEqual([entry["ordinal"] for entry in order["entries"]], list(range(1000)))
        inputs = json.loads((output / "inputs.json").read_text())
        fixed_paths = set()
        for entry in inputs["fixed"]:
            if isinstance(entry, dict):
                fixed_paths.add(entry["path"])
            else:
                path, mark = entry
                fixed_paths.update((path, mark["path"]))
        self.assertNotIn(str(self.plan), fixed_paths)

    def test_isolated_scope_has_independent_option_and_input_guards(self):
        scope = check.OVERLAP_ISOLATED
        corpus = ["--current-manifest", str(self.manifest), "--products", str(self.products)]
        for args, reason in (
            ([], "current manifest and products are required"),
            (corpus + ["--batch-plan", str(self.plan)], "refuses --batch-plan"),
            (corpus + ["--current-trace", str(self.plan)], "single-trace inputs require"),
            (corpus + ["--original-trace", str(self.plan)], "single-trace inputs require"),
            (corpus + ["--original-manifest", str(self.plan)], "single-trace inputs require"),
        ):
            self.run_accounting(1, reason, scope=scope, args=args)
            self.assertEqual(self.calls, [])
        with patch.dict(os.environ, {}, clear=True):
            self.run_accounting(1, "explicit RAVEN_OUTPUT_DIR", scope=scope)
        self.run_accounting(1, "products and batch plan paths require", scope="saved-overlap-109",
                            args=["--products", str(self.products)])
        with patch.object(check.sys, "platform", "linux"):
            self.run_accounting(1, "requires Darwin", scope=scope)
        self.write_inputs(trace_edit=lambda trace: trace["states"][-1]["last"].update(arg={"#bigint": "3"}))
        self.run_accounting(1, "illegal overlap action at row 60", scope=scope)
        self.write_inputs(ledger_edit=lambda rows: rows.clear())
        self.run_accounting(1, "predictions disagree with the receipt", scope=scope)
        self.assertEqual(self.calls, [])
        self.write_inputs()
        self.plan.unlink()
        self.run_accounting(1, "original overlap batch plan unavailable")
        self.assertEqual(self.calls, [])

    def test_isolated_scope_refuses_exact_stream_and_terminal_state_mismatches(self):
        scope = check.OVERLAP_ISOLATED
        for alter in (
            lambda s, o, e: (-15, o, e),
            lambda s, o, e: (0, b"deskproof overlap: 1 traces passed\n", b""),
            lambda s, o, e: (s, o, e[:-1]),
            lambda s, o, e: (s, o, e.replace(b"run.abstract_native_correspondence", b"run.frozen")),
            lambda s, o, e: (s, o, e.replace(b"failed trace 0", b"failed trace 1")),
            lambda s, o, e: (s, o, e.replace(b"/sim/1.itf.json", b"/sim/2.itf.json")),
            lambda s, o, e: (s, e, o),
        ):
            self.alter = lambda label, env, result: alter(*result) if label == "init-1" else result
            self.run_accounting(1, "unexpected Desk replay exit or streams", scope=scope)
            self.assertEqual([label for label, _, _ in self.calls], ["deskproof-build", "init-0", "init-1"])
        self.alter = lambda label, env, result: result
        self.timeout_label = "init-1"
        output = self.run_accounting(1, "no terminal verdict", scope=scope)
        self.assertEqual(json.loads((output / "init-1/process.json").read_text())["state"], "timeout")
        self.timeout_label = None
        self.interrupt_label = "init-1"
        output = self.run_accounting(1, "interrupted", scope=scope)
        process = json.loads((output / "init-1/process.json").read_text())
        self.assertEqual((process["state"], process["exit"]), ("interrupted", -9))
        self.assertEqual(self.kill.call_count, 2)

    def test_full_scope_refuses_incomplete_or_interrupted_batch(self):
        self.write_inputs(producer_plan=True)
        for alter in (
            lambda s, o, e: (-15, o, e),
            lambda s, o, e: (0, b"deskproof overlap: 3 traces passed\n", b""),
            lambda s, o, e: (s, o, e[:-1]),
            lambda s, o, e: (s, o, e.replace(b"step=12", b"step=13")),
            lambda s, o, e: (s, o, e.replace(b"run.abstract_native_correspondence", b"run.frozen")),
            lambda s, o, e: (s, o, e.replace(b"/sim/1.itf.json", b"/sim/0.itf.json")),
            lambda s, o, e: (s, e, o),
        ):
            self.alter = lambda label, env, result: alter(*result) if label == "init-batch" else result
            self.run_accounting(1, "unexpected Desk replay exit or streams: init-batch")
            self.assertEqual([label for label, _, _ in self.calls], ["deskproof-build", "init-batch"])
        self.alter = lambda label, env, result: result
        self.timeout_label = "init-batch"
        output = self.run_accounting(1, "no terminal verdict")
        self.assertEqual(json.loads((output / "init-batch/process.json").read_text())["state"], "timeout")
        self.timeout_label = None
        self.interrupt_label = "init-batch"
        outputs = set(self.store.iterdir())
        with self.assertRaises(KeyboardInterrupt):
            self.run_accounting()
        output, = set(self.store.iterdir()) - outputs
        self.assertFalse((output / "preflight.json").exists())
        self.assertEqual(list(self.scratch.iterdir()), [])
        self.assertEqual([label for label, _, _ in self.calls], ["deskproof-build", "init-batch"])
        process = json.loads((output / "init-batch/process.json").read_text())
        self.assertEqual((process["state"], process["exit"]), ("interrupted", -9))

    def test_observed_totals_are_checked_separately_from_staged_totals(self):
        stage = check.stage_overlap_corpus

        def altered_totals(*args):
            sources, staged, predictions, counts = stage(*args)
            return sources, staged, predictions, {**counts, "completeRows": counts["completeRows"] + 1}

        for scope in (check.OVERLAP_ACCOUNTING, check.OVERLAP_ISOLATED):
            with patch.object(check, "stage_overlap_corpus", side_effect=altered_totals):
                self.run_accounting(1, "wrong observed overlap corpus row totals", scope=scope)
            self.assertEqual(self.calls[-1][0], "init-2")

    def test_isolated_scope_refuses_drift_cleanup_and_incomplete_logs(self):
        def output_path():
            return Path(self.calls[-1][1][0]).parent

        for label, change, reason in (
            ("deskproof-build", lambda env: (self.products / "extra.itf.json").touch(), "wrong Desk inventory"),
            ("init-1", lambda env: (Path(env["TMPDIR"]) / "leak").mkdir(), "native scratch was not closed"),
            ("init-1", lambda env: (self.products / "1.itf.json").write_bytes(b"tampered"), "evidence changed"),
            ("init-1", lambda env: (output_path() / "sim/1.itf.json").write_bytes(b"tampered"), "evidence changed"),
            ("init-1", lambda env: (output_path() / "predictions.json").write_bytes(b"tampered"), "evidence changed"),
            ("init-1", lambda env: (output_path() / "derived-order.json").write_bytes(b"tampered"), "evidence changed"),
            ("init-2", lambda env: (output_path() / "deskproof.dependencies.json").unlink(), "missing preflight input"),
            ("init-2", lambda env: (output_path() / "init-0/stdout.log").unlink(), "evidence changed"),
        ):
            with self.subTest(label=label, reason=reason, change=change):
                self.write_inputs()

                def alter(current, env, result):
                    if current == label:
                        change(env)
                    return result

                self.alter = alter
                self.run_accounting(1, reason, scope=check.OVERLAP_ISOLATED)
                self.assertEqual(self.calls[-1][0], label)
                (self.products / "extra.itf.json").unlink(missing_ok=True)


class PreflightModeTests(unittest.TestCase):
    def test_direct_preflights_refuse_optimized_mode_before_build_by_default(self):
        import check_modes

        optimized, = check_modes.given(("speed",))
        # The mode guard must decide before inspecting any of the other inputs.
        preflights = (
            (check.preflight, ()),
            (check.overlap_preflight, ()),
            (check.overlap_originals_preflight, (None,)),
            (check.overlap_corpus_preflight, (None, None, None)),
            (check.overlap_isolated_preflight, (None, None)),
        )
        for env in ({}, {"ODIN_CHECK_RELEASE": ""}):
            for preflight, inputs in preflights:
                with (self.subTest(preflight=preflight.__name__, release=env.get("ODIN_CHECK_RELEASE")),
                      patch.dict(os.environ, env, clear=True),
                      patch.object(check, "build", side_effect=AssertionError("unexpected build")) as build):
                    with self.assertRaisesRegex(check.evidence.Rejected, "^invalid Odin mode$"):
                        preflight(None, None, None, optimized, *inputs)
                    build.assert_not_called()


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
        import check_modes

        checked, optimized = check_modes.given(("none", "speed"))
        for model, (count, _, _) in self.LANES.items():
            lane, pins = self.lane(model)
            for mode in (checked, optimized):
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
