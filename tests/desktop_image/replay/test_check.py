"""Admission and transcript rejections for the local image diagnostic."""
from contextlib import contextmanager
from dataclasses import asdict, replace
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import check
from derive_inventory import MODEL, digest, model_runs
from held import Archive, custody, decode_snapshot, read, recheck
from inventory import (HERE, MAX_BYTES, ROOT, VECTOR, VECTOR_SHA, Case, Entry, Input, Inventory, Rejected,
                       commands, expected_inventory, inventory, parse_vector, producers)
import probes

from alias_evidence import canonical, read_trace


class ScratchTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()


class BuildTest(ScratchTest):
    # .riela/incoming/imunits185.log, line 2. The fake compiler substitutes its
    # private argv[0] for the recorded installation path.
    VERSION = " version dev-2026-12-nightly:709b1cf\n"
    PIN = "dev-2026-12"

    def setUp(self):
        super().setUp()
        self.directory = self.root / "none"
        self.directory.mkdir(mode=0o700)
        self.compiler = self.root / "toolchain [fixture]" / "odin"
        self.compiler.parent.mkdir()
        self.linker = self.compiler.parent / "ld"
        self.linker.write_bytes(b"linker fixture")
        self.source = self.root / "source.odin"
        self.source.write_bytes(b"source fixture")
        self.closure = {"source_files": {self.source: digest(self.source.read_bytes())}, "load_files": {}}
        self.report = {"build": []}

    def fake_compiler(self, *, prefix='"$0"', tail=VERSION, stderr="", status=0, dependencies=None):
        if dependencies is None:
            dependencies = {key: list(map(str, values)) for key, values in self.closure.items()}
        self.compiler.write_text(f"""#!/bin/sh
case "$1" in
  version)
    printf '%s%s' {prefix} {shlex.quote(tail)}
    printf '%s' {shlex.quote(stderr)} >&2
    exit {status}
    ;;
  build)
    for flag in "$@"; do
      case "$flag" in
        -out:*) output=${{flag#-out:}} ;;
        -export-dependencies-file:*) dependencies=${{flag#-export-dependencies-file:}} ;;
      esac
    done
    printf 'binary fixture' > "$output" && chmod 700 "$output" &&
      printf '%s' {shlex.quote(json.dumps(dependencies))} > "$dependencies"
    ;;
  *) exit 2 ;;
esac
""")
        self.compiler.chmod(0o700)
        return {path: digest(path.read_bytes()) for path in (self.compiler, self.linker)}

    def build(self, tools, compiler=None):
        return check.build(self.root, self.directory, "none", compiler or self.compiler, self.PIN,
                           tools, self.closure, self.report)

    def test_exact_compiler_stdout_and_bound_build_invocation(self):
        tools = self.fake_compiler()
        binary, graph, bindings, marks = self.build(tools)
        version, build = self.report["build"]
        self.assertEqual(check.stream(version, "stdout"), os.fsencode(self.compiler) + self.VERSION.encode())
        self.assertEqual(check.stream(version, "stderr"), b"")
        self.assertEqual(version["command"]["argv"], (str(self.compiler), "version"))
        self.assertEqual(build["command"]["argv"], (
            str(self.compiler), "build", str(HERE), "-o:none", "-vet", "-vet-nil-deref",
            "-vet-uninitialized", "-vet-atomic-access", f"-out:{binary.path}",
            "-export-dependencies:json", f"-export-dependencies-file:{graph.path}",
        ))
        for record in (version, build):
            self.assertEqual(record["command"]["cwd"], self.root)
            self.assertEqual(record["command"]["env"], check.environment(self.directory))
            self.assertTrue(record["complete"])
        self.assertEqual(bindings, {**tools, **self.closure["source_files"]})
        self.assertEqual({path: item["sha256"] for path, item in marks.items()}, bindings)
        self.assertEqual(self.report["buildInputs"], list(marks.values()))
        self.assertIn("system linker and SDK", self.report["toolProvenanceGap"])

    def test_wrong_compiler_path_pin_or_version_syntax_stops_before_build(self):
        wrong_path = shlex.quote(str(self.root / "other" / "odin"))
        cases = {
            "wrong-path": {"prefix": wrong_path},
            "basename": {"prefix": "odin"},
            "extra-prefix": {"prefix": 'extra"$0"'},
            "wrong-pin": {"tail": self.VERSION.replace(self.PIN, "dev-2026-11")},
            "nightly-tail": {"tail": self.VERSION.replace("709b1cf", "xyz")},
            "extra-token": {"tail": self.VERSION.rstrip("\n") + " extra\n"},
            "extra-line": {"tail": self.VERSION + "extra\n"},
            "stderr": {"stderr": "unexpected warning\n"},
        }
        for name, options in cases.items():
            with self.subTest(name=name):
                self.directory = self.root / name
                self.directory.mkdir(mode=0o700)
                self.report = {"build": []}
                tools = self.fake_compiler(**options)
                with self.assertRaisesRegex(Rejected, "compiler version differs"):
                    self.build(tools)
                record, = self.report["build"]
                self.assertEqual(record["command"]["argv"], (str(self.compiler), "version"))
                self.assertFalse((self.directory / "build").exists())

    def test_rejects_matching_stdout_from_wrong_executable_name(self):
        self.fake_compiler()
        other = self.compiler.with_name("other")
        self.compiler.rename(other)
        with self.assertRaisesRegex(Rejected, "compiler version differs"):
            self.build({other: digest(other.read_bytes())}, compiler=other)
        self.assertFalse((self.directory / "build").exists())

    def test_compiler_exit_must_match(self):
        tools = self.fake_compiler(status=1)
        with self.assertRaisesRegex(Rejected, "unexpected child result"):
            self.build(tools)
        record, = self.report["build"]
        self.assertEqual(record["exit"], 1)
        self.assertFalse((self.directory / "build").exists())

    def test_tool_pin_mismatch_and_conflict_stop_before_invocation(self):
        tools = self.fake_compiler()
        for path in tools:
            with self.subTest(path=path), self.assertRaisesRegex(Rejected, "build input differs from reviewed pin"):
                self.build({**tools, path: "0" * 64})
        with self.assertRaisesRegex(Rejected, "conflicting tool/source pins"):
            self.build({**tools, self.source: "0" * 64})
        self.assertEqual(self.report["build"], [])
        self.assertFalse((self.directory / "version").exists())

    def test_exported_dependencies_must_match_review(self):
        tools = self.fake_compiler(dependencies={"source_files": [], "load_files": []})
        with self.assertRaisesRegex(Rejected, "compiled dependency closure differs from review"):
            self.build(tools)
        self.assertEqual(len(self.report["build"]), 2)
        self.assertNotIn("binary", self.report)


class ReviewTest(ScratchTest):
    def setUp(self):
        super().setUp()
        self.checkout = self.root / "checkout"
        self.checkout.mkdir()
        (self.checkout / "mise.toml").write_text('[tools]\nodin = "dev-2026-12"\n')
        self.revision = "1" * 40
        self.archive = self.root / "archive"
        self.record = self.root / "review.json"
        self.compiler = self.root / "odin"
        self.compiler.write_bytes(b"compiler fixture")
        self.compiler.chmod(0o700)
        self.tools = {self.compiler: digest(self.compiler.read_bytes())}
        sources = [HERE / name for name in ("main.odin", "wire.odin", "compare.odin")]
        sources += [self.checkout / path for path in (
            "odin/desktopimage/transition.odin", "vendor/raven/quint-odin/wire.odin",
        )]
        self.closure = {"source_files": dict.fromkeys(sources, "2" * 64), "load_files": {}}
        self.reviewed_closure = {"source_files": dict.fromkeys(map(str, sources), "2" * 64), "load_files": {}}
        self.body = {
            "version": 1, "revision": self.revision, "vectorSha256": VECTOR_SHA,
            "archive": str(self.archive), "custody": str(self.root / "custody"),
            "source": {"directed": MODEL + "::{test}", "random": MODEL},
            "refusal": {key: "reviewed fixture diagnostic" for key in check.REFUSALS},
            "compiler": str(self.compiler), "toolFiles": {str(self.compiler): self.tools[self.compiler]},
            "dependencies": {"none": self.reviewed_closure},
        }

    def load(self, *, mode="none", pin=None):
        raw = json.dumps(self.body).encode()
        self.record.write_bytes(raw)
        return check.load_review(self.record, pin or digest(raw), self.checkout, self.revision, self.archive, mode)

    def test_valid_review_binds_selected_modes_and_pins(self):
        with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": ""}):
            mark, body, compiler, version, tools, closure = self.load()
        self.assertEqual(mark.path, self.record)
        self.assertEqual(mark.sha256, digest(self.record.read_bytes()))
        self.assertEqual(body, self.body)
        self.assertEqual((compiler, version, tools, closure),
                         (self.compiler, "dev-2026-12", self.tools, self.closure))
        with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": "1"}):
            with self.assertRaisesRegex(Rejected, "review must cover each selected mode"):
                self.load()
            self.body["dependencies"]["speed"] = self.reviewed_closure
            self.assertEqual(self.load(mode="speed")[-1], self.closure)

    def test_rejects_wrong_review_digest_and_missing_compiler_pin(self):
        with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": ""}):
            with self.assertRaisesRegex(Rejected, "pinned input changed"):
                self.load(pin="0" * 64)
            self.body["toolFiles"] = {}
            with self.assertRaisesRegex(Rejected, "missing pinned executable compiler"):
                self.load()


class PlanTest(ScratchTest):
    def setUp(self):
        super().setUp()
        self.plan = expected_inventory()
        self.directory = self.root / "none"
        self.binary = self.directory / "desktop-image-replay"
        self.lane = self.directory / "snapshots/random"
        self.cases = tuple(entry.case for entry in self.plan.random)

    def test_held_commands_carry_the_frozen_pins(self):
        roster = commands(self.binary, self.lane, "held-random", self.cases, "none")
        self.assertEqual(len(roster), 1000)
        self.assertEqual(len({case.label for case in roster}), 1000)
        for number, (command, entry) in enumerate(zip(roster, self.plan.random, strict=True)):
            operand = self.lane / f"{number}.itf.json"
            self.assertEqual(command.argv, (str(self.binary), "81", str(operand)))
            self.assertEqual(command.inputs, (Input(operand, entry.file_sha256),))
            self.assertEqual(command.products, ())

    def test_invalid_plan_rejected(self):
        wrong = [
            (self.lane, "image-random", self.cases, "none"),
            (self.lane, "held-directed", self.cases, "none"),
            (self.lane, "sim", self.cases, "none"),
            (self.lane, "held-random", self.cases, "other"),
            (self.lane, "held-random", self.cases[:-1], "none"),
            (self.lane, "held-random", self.cases + self.cases[:1], "none"),
            (self.lane, "held-random", self.cases[:1] + self.cases[:1] + self.cases[2:], "none"),
            (self.lane, "held-random", self.cases[1:2] + self.cases[:1] + self.cases[2:], "none"),
            (self.lane, "held-random", tuple(sorted(self.cases, key=lambda case: case.name)), "none"),
        ]
        for lane, label, cases, mode in wrong:
            with self.subTest(label=label, mode=mode), self.assertRaises(Rejected):
                commands(self.binary, lane, label, cases, mode)

    def test_case_types_bounds_and_paths(self):
        for name, rows in (("../0.itf.json", 81), ("00.itf.json", 81), ("0.itf.json", True),
                           ("0.itf.json", 0), ("0.itf.json", 82), ("0.itf.json", "81")):
            with self.subTest(name=name, rows=rows), self.assertRaises(Rejected):
                Case(name, rows)
        self.assertEqual(Case("0.itf.json", 1).rows, 1)
        self.assertEqual(Case("0.itf.json", 81).rows, 81)

    def test_wrong_revision_and_missing_review_do_not_call_consumer(self):
        with patch.object(check, "git") as git, patch.object(check, "foreground") as native:
            with self.assertRaises(Rejected):
                check.check_revision(ROOT, "HEAD")
            with self.assertRaises(Rejected):
                check.load_review(self.root / "review", "", ROOT, "0" * 40, self.root / "archive", "none")
            git.assert_not_called()
            native.assert_not_called()

    def test_wrong_pin_and_wrong_model_rejected(self):
        wrong = self.root / "vector"
        wrong.write_bytes(VECTOR.read_bytes()[:-1])
        model = self.root / "source"
        model.write_bytes((ROOT / MODEL).read_bytes() + b" ")
        for path, ledger in ((ROOT / MODEL, Input(wrong, digest(wrong.read_bytes()))),
                             (ROOT / MODEL, Input(wrong, VECTOR_SHA)),
                             (model, Input(VECTOR, VECTOR_SHA))):
            with self.assertRaises(Rejected):
                inventory(path, ledger)

    def test_static_roster_checks_compensating_lengths_and_crossed_lanes(self):
        raw = VECTOR.read_bytes()
        runs = model_runs((ROOT / MODEL).read_bytes())
        bad = raw.replace(b"release_a_run.itf.json\t64", b"release_a_run.itf.json\t63")
        bad = bad.replace(b"release_b_run.itf.json\t64", b"release_b_run.itf.json\t65")
        lines = raw.splitlines(keepends=True)
        for data in (bad, b"".join(lines[107:] + lines[:107]), b"".join(lines[:-1]),
                     lines[0] + raw, b"".join(lines[1:2] + lines[:1] + lines[2:])):
            with self.assertRaises(Rejected):
                parse_vector(data, runs)

    def test_live_plans_do_not_replace_held_pins(self):
        planned = producers(self.plan)
        self.assertEqual(tuple(producer.label for producer in planned), ("image-directed", "image-random"))
        self.assertEqual(planned[0].traces.cases[:2], (("release_a_run", 64), ("release_b_run", 64)))
        self.assertEqual(planned[1].traces.cases, ((None, 81),) * 1000)
        with self.assertRaises(Rejected):
            producers(replace(self.plan, random=self.plan.random[:-1]))


class AdmissionTest(ScratchTest):
    def setUp(self):
        super().setUp()
        self.archive = self.root / "archive"
        directed, sim = self.archive / "directed", self.archive / "sim"
        directed.mkdir(parents=True)
        sim.mkdir()
        fixture = probes.fixture((HERE / "replay_test.odin").read_text())
        self.paths = (directed / "a_run.itf.json", sim / "0.itf.json")
        self.raw = tuple(self.wire(fixture, note) for note in ("one", "two"))
        for path, raw in zip(self.paths, self.raw, strict=True):
            path.write_bytes(raw)
        entries = [Entry(Case(path.name, 4), digest(raw), digest(canonical(read_trace(raw))))
                   for path, raw in zip(self.paths, self.raw, strict=True)]
        self.plan = Inventory((entries[0],), (entries[1],))

    def wire(self, fixture, note):
        doc = json.loads(fixture)
        doc["#meta"].update(source=MODEL, note=note)
        return canonical(doc)

    def test_directory_tail_and_extra_entries(self):
        missing = self.paths[1]
        missing.unlink()
        with self.assertRaises(Rejected):
            Archive(self.archive, self.plan)
        missing.write_bytes(self.raw[1])
        (missing.parent / "00.itf.json").write_bytes(self.raw[1])
        with self.assertRaises(Rejected):
            Archive(self.archive, self.plan)

    def test_file_identity_and_metadata_changes(self):
        first, second = self.paths
        first.write_bytes(self.raw[1])
        second.write_bytes(self.raw[0])
        with self.assertRaises(Rejected):
            Archive(self.archive, self.plan)
        second.write_bytes(self.raw[1])
        first.write_bytes(self.raw[0].replace(b'"note":"one"', b'"note":"new"'))
        with self.assertRaises(Rejected):
            Archive(self.archive, self.plan)

    def test_alias_symlink_fifo_and_over_cap(self):
        first, second = self.paths
        second.unlink()
        for create in (lambda: os.link(first, second), lambda: second.symlink_to(first),
                       lambda: os.mkfifo(second), lambda: second.write_bytes(b"x" * (MAX_BYTES + 1))):
            create()
            with self.assertRaises(Rejected):
                Archive(self.archive, self.plan)
            second.unlink()

    def test_read_boundaries_and_same_byte_replacement(self):
        path = self.root / "bounded"
        path.write_bytes(b"x" * MAX_BYTES)
        mark, raw = read(path)
        self.assertEqual(len(raw), MAX_BYTES)
        replacement = self.root / "replaced"
        replacement.write_bytes(raw)
        replacement.replace(path)
        with self.assertRaises(Rejected):
            recheck(mark)
        path.write_bytes(b"")
        with self.assertRaises(Rejected):
            read(path)
        path.write_bytes(b"y")
        self.assertEqual(read(path)[1], b"y")

    def test_read_only_custody_is_required(self):
        with self.assertRaises(Rejected):
            with custody(self.archive):
                self.fail("writable fixture must not enter custody")

    def test_read_only_custody_holds_and_rechecks_both_lanes(self):
        readonly = SimpleNamespace(f_flag=os.ST_RDONLY)
        with patch("held.os.fstatvfs", return_value=readonly) as mounts:
            with custody(self.archive):
                admitted = Archive(self.archive, self.plan)
                self.assertEqual(len(admitted.files), 2)
                self.assertEqual(mounts.call_count, 3)
            self.assertEqual(mounts.call_count, 6)

    def test_custody_rejects_writable_lane_at_entry_and_exit(self):
        readonly = SimpleNamespace(f_flag=os.ST_RDONLY)
        writable = SimpleNamespace(f_flag=0)
        with patch("held.os.fstatvfs", side_effect=[readonly, readonly, writable]):
            with self.assertRaisesRegex(Rejected, "outside the read-only mount: sim"):
                with custody(self.archive):
                    self.fail("a writable lane must not enter custody")
        with patch("held.os.fstatvfs", side_effect=[readonly] * 4 + [writable]):
            with self.assertRaisesRegex(Rejected, "outside the read-only mount: directed"):
                with custody(self.archive):
                    Archive(self.archive, self.plan)

    def test_invalid_decoded_metadata_count_and_types(self):
        entry, = self.plan.directed
        raw = self.raw[0]
        candidates = (raw.replace(b'"source":"specs/', b'"source":"other/'),
                      raw.replace(b'"index":0', b'"index":false', 1),
                      raw.replace(b'"index":0', b'"index":0,"index":0', 1),
                      raw.replace(b'"#bigint":"0"', b'"#bigint":"00"', 1),
                      raw.replace(b'"format":"ITF"', b'"format":"ITF","format":"ITF"', 1))
        for candidate in candidates:
            with self.subTest(length=len(candidate)), self.assertRaises(Rejected):
                decode_snapshot(candidate, entry, MODEL)
        with self.assertRaises(Rejected):
            decode_snapshot(raw, replace(entry, case=Case(entry.case.name, 3)), MODEL)

    def test_snapshot_and_source_drift_after_copy(self):
        archived = Archive(self.archive, self.plan)
        dest = self.root / "local"
        dirs, copies = archived.copy(dest, self.root / "staging", {"directed": MODEL, "random": MODEL})
        target = copies[("random", "0.itf.json")].path
        target.write_bytes(self.raw[0])
        with self.assertRaises(Rejected):
            archived.recheck(dest, dirs, copies)

    def test_drift_during_snapshot_never_returns_a_copy_plan(self):
        from held import snapshot
        archived = Archive(self.archive, self.plan)

        def replace_source(item, slot, **options):
            copy = snapshot(item, slot, **options)
            replacement = item.path.with_suffix(".replacement")
            replacement.write_bytes(item.path.read_bytes())
            replacement.replace(item.path)
            return copy

        with patch("held.snapshot", side_effect=replace_source), self.assertRaises(Rejected):
            archived.copy(self.root / "local", self.root / "staging", {"directed": MODEL, "random": MODEL})

    def test_snapshot_sync_or_cleanup_failure_never_returns_a_copy_plan(self):
        for stage in ("snapshot", "sync_directory"):
            archived = Archive(self.archive, self.plan)
            with patch(f"held.{stage}", side_effect=OSError("injected failure")), self.assertRaises(OSError):
                archived.copy(self.root / stage, self.root / f"{stage}-slots", {"directed": MODEL, "random": MODEL})
        archive = Archive(self.archive, self.plan)
        rmdir = Path.rmdir

        def fail_slot_cleanup(path):
            if path.parent.name == "cleanup-slots":
                raise OSError("injected slot cleanup failure")
            return rmdir(path)

        with patch.object(Path, "rmdir", fail_slot_cleanup), self.assertRaisesRegex(OSError, "cleanup failure"):
            archive.copy(self.root / "cleanup", self.root / "cleanup-slots", {"directed": MODEL, "random": MODEL})

    def test_failed_read_close_cannot_admit_an_archive(self):
        fdopen = os.fdopen

        @contextmanager
        def failing_close(fd, mode):
            with fdopen(fd, mode) as file:
                yield file
            raise OSError("injected close failure")

        with patch("held.os.fdopen", side_effect=failing_close), self.assertRaisesRegex(OSError, "close failure"):
            Archive(self.archive, self.plan)

    def test_replacement_during_consumer_is_rejected_before_next_dispatch(self):
        archived = Archive(self.archive, self.plan)
        directory = self.root / "none"
        directory.mkdir()
        _, copies = archived.copy(directory / "snapshots", directory / "staging", {"directed": MODEL, "random": MODEL})
        binary = directory / "desktop-image-replay"
        binary.write_bytes(b"unused")
        binary_mark, _ = read(binary)

        def plan(binary, lane, label, cases, mode):
            case, = cases
            saved = copies[(lane.name, case.name)]
            return (check.Command(label, (str(binary), str(case.rows), str(saved.path)), ROOT, (),
                                  (Input(saved.path, saved.sha256),), 1, lines=("Replayed 1 traces and 4 rows",)),)

        def change_operand(command, folder, records):
            path, = (item.path for item in command.inputs)
            replacement = path.with_suffix(".replacement")
            replacement.write_bytes(path.read_bytes())
            replacement.chmod(0o600)
            replacement.replace(path)
            return dict(state="exited", complete=True, exit=0)

        outputs = lambda record, stream: b"Replayed 1 traces and 4 rows\n" if stream == "stdout" else b""
        with (patch.object(check, "commands", side_effect=plan),
              patch.object(check, "foreground", side_effect=change_operand) as consumer,
              patch.object(check, "stream", side_effect=outputs),
              self.assertRaisesRegex(Rejected, "identity changed")):
            check.run_held(self.plan, archived, directory, binary_mark, copies, "none", [])
        consumer.assert_called_once()


class ForegroundTest(ScratchTest):
    def setUp(self):
        super().setUp()
        self.folder = self.root / "child"
        self.records = []

    def command(self, script, *, timeout=5, exit=0):
        return check.Command("child", (sys.executable, "-c", script), self.root,
                             check.environment(self.root), (), timeout, exit=exit)

    def assert_outcome(self, record, state, exit, *, complete=True):
        self.assertEqual((record["state"], record["exit"], record["complete"]), (state, exit, complete))
        saved = json.loads((self.folder / "outcome.json").read_bytes())
        self.assertEqual(saved, check.evidence_value(record))
        for name in ("stdout", "stderr"):
            self.assertEqual(record[name]["path"], str(self.folder / name))
            raw = check.stream(record, name)
            self.assertEqual((record[name]["length"], record[name]["sha256"]), (len(raw), digest(raw)))

    def test_exit_captures_complete_separate_streams_and_closed_stdin(self):
        command = self.command(
            "import sys; assert sys.stdin.buffer.read() == b''; "
            "print('out'); print('err', file=sys.stderr); sys.exit(7)", exit=7,
        )
        record = check.foreground(command, self.folder, self.records)
        self.assertEqual(self.records, [record])
        self.assertEqual(record["command"], asdict(command))
        self.assert_outcome(record, "exited", 7)
        self.assertEqual(check.stream(record, "stdout"), b"out\n")
        self.assertEqual(check.stream(record, "stderr"), b"err\n")

    def test_timeout_records_kill_and_complete_streams(self):
        command = self.command("import time; time.sleep(60)", timeout=1)
        with self.assertRaisesRegex(Rejected, "unexpected child result .*timeout"):
            check.foreground(command, self.folder, self.records)
        record, = self.records
        self.assert_outcome(record, "timeout", -signal.SIGKILL)

    def test_signal_is_recorded_as_numeric_child_exit(self):
        command = self.command("import os, signal; os.kill(os.getpid(), signal.SIGTERM)")
        with self.assertRaisesRegex(Rejected, "unexpected child result"):
            check.foreground(command, self.folder, self.records)
        record, = self.records
        self.assert_outcome(record, "exited", -signal.SIGTERM)

    def test_interrupted_wait_kills_and_reaps_child(self):
        wait = subprocess.Popen.wait
        interrupted = []

        def interrupt_once(child, timeout=None):
            if timeout is not None:
                interrupted.append(child.pid)
                raise KeyboardInterrupt
            return wait(child)

        command = self.command("import time; time.sleep(60)")
        with patch.object(subprocess.Popen, "wait", autospec=True, side_effect=interrupt_once):
            with self.assertRaises(KeyboardInterrupt):
                check.foreground(command, self.folder, self.records)
        pid, = interrupted
        with self.assertRaises(ChildProcessError):
            os.waitpid(pid, os.WNOHANG)
        record, = self.records
        self.assert_outcome(record, "interrupted", -signal.SIGKILL, complete=False)


class TranscriptTest(ScratchTest):
    def test_ordinary_entry_refuses(self):
        with patch("sys.argv", ["check.py"]), patch.object(check, "foreground") as native:
            with self.assertRaises(SystemExit) as error:
                check.main()
            self.assertEqual(error.exception.code, 2)
            native.assert_not_called()

    def test_wrong_status_signal_timeout_and_inexact_streams(self):
        command = check.Command("case", ("binary",), ROOT, (), (), 1, lines=("Replayed 1 traces and 4 rows",))
        clean = dict(state="exited", complete=True, exit=0)
        stdout = b"Replayed 1 traces and 4 rows\n"
        for record, out, err in ((dict(clean, exit=-9), stdout, b""), (dict(clean, exit=True), stdout, b""),
                                 (dict(clean, state="timeout"), stdout, b""), (dict(clean, complete=False), stdout, b""),
                                 (clean, stdout[:-1], b""), (clean, stdout * 2, b""), (clean, stdout, b"warning\n")):
            with self.assertRaises(Rejected):
                check.verify_positive(command, record, out, err)

    def test_completed_roster_rejects_omission_repetition_and_reordering(self):
        one = check.Command("one", ("binary", "4", "one"), ROOT, (), (), 1)
        two = replace(one, label="two", argv=("binary", "4", "two"))
        a, b = (dict(command=asdict(command)) for command in (one, two))
        for records in ([a], [a, a], [a, b, b], [b, a]):
            with self.assertRaises(Rejected):
                check.match_dispatch((one, two), records)

    def test_semantic_probe_checks_first_row_and_field(self):
        clean = probes.fixture((HERE / "replay_test.odin").read_text())
        roster = {probe.name: probe for probe in probes.probes(clean)}
        probe = roster["first-of-two"]
        operand = self.root / "fixture.itf.json"
        expected = (json.dumps(str(operand)) + " row 2: divergence at requested\nexpected x\nactual   y\n").encode()
        for error in (expected.replace(b"row 2", b"row 3"), expected.replace(b"requested", b"reply"),
                      expected[:-1], expected + b"extra\n"):
            with self.assertRaises(Rejected):
                probes.verify(probe, operand, b"", error, {})
        self.assertEqual(roster["drop-row-3"].count, "4")
        self.assertEqual(len(json.loads(roster["drop-row-3"].raw)["states"]), 3)


if __name__ == "__main__":
    unittest.main()
