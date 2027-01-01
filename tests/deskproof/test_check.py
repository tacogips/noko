"""Unit controls for the Desk replay plans and saved handoff preflight."""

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
