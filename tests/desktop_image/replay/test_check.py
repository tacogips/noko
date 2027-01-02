"""Admission and transcript rejections for the local image diagnostic."""
from contextlib import contextmanager, redirect_stderr
from dataclasses import asdict, replace
from io import StringIO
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
import check_modes
from derive_inventory import (BATCH_SHA, CONSUMER_REVISION, HISTORICAL_PIN, HISTORICAL_RAVEN_SHA,
                              MODEL, MODEL_SHA, PINS, SOURCE_REVISION, digest, model_runs)
from held import Archive, custody, decode_snapshot, read, recheck
from inventory import (HERE, MAX_BYTES, ROOT, VECTOR, VECTOR_SHA, Case, Entry, Input, Inventory, Rejected,
                       commands, expected_inventory, inventory, parse_vector, producers)
import probes

from alias_evidence import canonical, read_trace


CHECKED, SPEED = check_modes.given(("none", "speed"))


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
            self.body["dependencies"][SPEED] = self.reviewed_closure
            self.assertEqual(self.load(mode=SPEED)[-1], self.closure)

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


class OwnerPlanTest(ScratchTest):
    def setUp(self):
        super().setUp()
        self.plan = expected_inventory()
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.mutations = Path(scratch.name).resolve()
        self.fixture = probes.fixture((HERE / "replay_test.odin").read_text())
        fixture = self.mutations / "reviewed-fixture"
        fixture.write_bytes(self.fixture)
        compiler = {"path": str(self.mutations / "odin"), "sha256": "a" * 64}
        self.review = {
            "builds": {"compiler": compiler, "toolchain": [compiler], "compilerVersion": "dev-2026-12"},
            "rosters": {
                "probeSource": {"path": str(HERE / "probes.py"), "sha256": digest((HERE / "probes.py").read_bytes())},
                "probeFixture": {"path": str(fixture), "sha256": digest(self.fixture)},
                "guards": [dict(zip(("effect", "observation", "afterFailure", "admit", "match", "claim"), row))
                           for row in check.schema.GUARDS],
                "controls": [dict(zip(("name", "count", "exit", "site", "row", "field"), row))
                             for row in check.schema.CONTROLS],
            },
            "diagnostic": {"refusal": {site: site for site in check.REFUSALS}},
        }

    def owner_plan(self, modes=("none",), run=None):
        run = self.root if run is None else run
        self.review["builds"]["byMode"] = {
            mode: {target: {"dependencies": {"source_files": {}, "load_files": {}}}
                   for target in check.schema.BUILD_TARGETS} for mode in modes}
        self.review["rosters"]["byMode"] = {
            mode: {"desktopimage": list(check.IMAGE_TESTS), "replay": list(check.schema.REPLAY_TESTS)}
            for mode in modes}
        return check.owner_plan(run, self.plan, modes, self.review, self.mutations)

    def check_plan(self, plan):
        return check.check_plan(self.root, plan, review=self.review, mutations_root=self.mutations)

    def test_exact_formal_argv_and_labels(self):
        planned = check.formal_plan(self.plan)
        self.assertEqual(tuple((entry.label, entry.argv) for entry in planned), (
            ("image-check", ("raven", "quint", "check", MODEL)),
            ("image-directed", ("quint", "test", MODEL, "--backend", "rust", "--match",
                                "_run$", "--seed", "12345", "--out-itf", "{output}/{test}.itf.json")),
            ("image-random", ("quint", "run", MODEL, "--backend", "rust", "--invariant", "safe",
                              "--max-samples", "1000", "--max-steps", "80", "--seed", "12345",
                              "--n-traces", "1000", "--out-itf", "{output}/{seq}.itf.json")),
            ("image-safe", ("raven", "quint", "verify", MODEL, "--invariant", "safe")),
            *((step, ("raven", "quint", "refute", MODEL, "safe", "--step", step))
              for step in ("outerFirst", "skipAppTicket", "reuseAppAcceptance", "hashBeforeStaple",
                           "acceptForeignManifest", "publishAfterFailure")),
        ))
        self.assertEqual(planned[1:3], producers(self.plan))
        self.assertTrue(all(entry.destination is None and entry.traces is None
                            for entry in (*planned[:1], *planned[3:])))

    def test_live_paths_and_environments_in_both_modes(self):
        with patch.dict(os.environ, ODIN_CHECK_RELEASE="1"):
            plan = self.owner_plan((CHECKED, SPEED))
            self.assertEqual(self.check_plan(plan), (CHECKED, SPEED))
        for mode in (CHECKED, SPEED):
            held, live = (tuple(command for command in plan.commands if command.label.startswith(
                (f"{mode}-{prefix}-directed-", f"{mode}-{prefix}-random-"))) for prefix in ("held", "image"))
            self.assertEqual(sum(int(command.argv[1]) for command in live), 84620)
            self.assertEqual(len(live), 1107)
            expected = ((stream, ordinal, entry)
                        for stream, entries in (("directed", self.plan.directed), ("random", self.plan.random))
                        for ordinal, entry in enumerate(entries))
            binary = str(self.root / mode / "desktop-image-replay")
            for previous, command, (stream, ordinal, entry) in zip(held, live, expected, strict=True):
                label = f"image-{stream}"
                snapshot = self.root / mode / "snapshots" / stream / entry.case.name
                self.assertEqual(previous.label, f"{mode}-held-{stream}-{ordinal}")
                self.assertEqual(previous.argv, (binary, str(entry.case.rows), str(snapshot)))
                self.assertEqual(previous.inputs, (Input(snapshot, entry.file_sha256),))
                self.assertEqual(command.label, f"{mode}-{label}-{ordinal}")
                self.assertEqual(command.argv, (binary, str(entry.case.rows),
                                 str(self.root / "current/products" / stream / entry.case.name)))
                self.assertEqual(command.env, previous.env)
                self.assertEqual(command.mode, mode)
                self.assertEqual(command.inputs, ())
                self.assertEqual(command.products, (check.dispatch.Use(label, (entry.case.name,)),))

    def test_plan_refuses_changed_formal_or_replay_positions(self):
        for release, modes in (("", ("none",)), ("1", (CHECKED, SPEED))):
            with patch.dict(os.environ, ODIN_CHECK_RELEASE=release):
                plan = self.owner_plan(modes)
                self.assertEqual(self.check_plan(plan), modes)
                roster = plan.commands
                positions = {command.label: index for index, command in enumerate(roster)}
                mode = modes[-1]
                directed = positions[f"{mode}-image-directed-0"]
                random = positions[f"{mode}-image-random-0"]
                last = roster[-1]
                other_mode = SPEED if mode == CHECKED else CHECKED
                wrong_source = roster[directed].argv[-1]
                for name, selected in (
                    ("omitted", roster[:-1]),
                    ("surplus", roster + roster[:1]),
                    ("build order", roster[1:2] + roster[:1] + roster[2:]),
                    ("replay order", roster[:directed] + roster[random:] + roster[directed:random]),
                    ("wrong mode", roster[:-1] + (replace(last, mode=other_mode),)),
                    ("wrong operand", roster[:-1] + (replace(last, argv=(*last.argv[:2], wrong_source)),)),
                ):
                    with self.subTest(modes=modes, change=name):
                        self.assertNotEqual(roster, selected)
                        with self.assertRaisesRegex(Rejected, "wrong ordered owner command plan"):
                            self.check_plan(replace(plan, commands=selected))
                for index, producer in enumerate(plan.producers):
                    for changed in (replace(producer, label="other"),
                                    replace(producer, argv=("check", MODEL))):
                        with (self.subTest(modes=modes, producer=producer.label, changed=changed),
                              self.assertRaisesRegex(Rejected, f"wrong formal producer plan at {index}:")):
                            self.check_plan(replace(plan, producers=(
                                *plan.producers[:index], changed, *plan.producers[index + 1:],
                            )))
        with patch.dict(os.environ, ODIN_CHECK_RELEASE=""):
            default_plan = self.owner_plan()
            with self.assertRaises(Rejected):
                check.live_commands(self.root, self.plan, SPEED)
        with patch.dict(os.environ, ODIN_CHECK_RELEASE="1"), self.assertRaises(Rejected):
            self.check_plan(default_plan)

    def test_live_rejects_changed_inventory_relative_and_aliased_roots(self):
        for bad in (replace(self.plan, random=self.plan.random[:-1]),
                    replace(self.plan, directed=self.plan.directed[::-1]),
                    replace(self.plan, directed=self.plan.random)):
            with self.assertRaises(Rejected):
                check.live_commands(self.root, bad, "none")
        with self.assertRaises(Rejected):
            check.live_commands(Path("relative"), self.plan, "none")
        alias = self.root / "elsewhere"
        alias.mkdir()
        (self.root / "current").symlink_to(alias, target_is_directory=True)
        with self.assertRaises(Rejected):
            check.live_commands(self.root, self.plan, "none")

    def test_ordinary_cli_refuses_before_opening_a_run(self):
        for args in ([], ["--revision", "0" * 40],
                     ["--revision", "0" * 40, "--archive", str(self.root)]):
            with (patch.object(sys, "argv", ["check.py", *args]), redirect_stderr(StringIO()),
                  patch.object(check.dispatch, "_mkdir") as mkdir, patch.object(check, "replay_only") as replay):
                with self.assertRaises(SystemExit) as outcome:
                    check.main()
                self.assertEqual(outcome.exception.code, 2)
                mkdir.assert_not_called()
                replay.assert_not_called()

    def test_entire_plan_has_builds_rosters_probes_and_one_byte_mutation_per_mode(self):
        with patch.dict(os.environ, ODIN_CHECK_RELEASE="1"):
            plan = self.owner_plan((CHECKED, SPEED))
            self.assertEqual(plan.probe_modes, (CHECKED, SPEED))
            self.assertEqual(tuple(command.mode for command in plan.preflights), plan.probe_modes)
            for mode, mutation in zip((CHECKED, SPEED), plan.mutations, strict=True):
                commands = [command for command in plan.commands if command.mode == mode]
                self.assertEqual([command.label for command in commands[:5]],
                                 [f"{mode}-{step}" for step in ("build-replay", "build-desktopimageTests",
                                    "test-desktopimageTests", "build-replayTests", "test-replayTests")])
                for build in (commands[0], commands[1], commands[3]):
                    self.assertIn(f"-o:{mode}", build.argv)
                    self.assertIn("-export-dependencies:json", build.argv)
                    self.assertEqual(len(build.outputs), 2)
                for build, native, names in ((commands[1], commands[2], check.IMAGE_TESTS),
                                             (commands[3], commands[4], check.schema.REPLAY_TESTS)):
                    self.assertIn("-build-mode:test", build.argv)
                    self.assertIn("-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", build.argv)
                    self.assertTrue(native.unfiltered)
                    self.assertEqual(native.argv, (str(build.outputs[0]),))
                    self.assertEqual(native.tests, names)
                phases = commands[-3:]
                self.assertEqual([command.exit for command in phases], [0, 1, 0])
                self.assertTrue(all(command.inputs == (mutation.source,) and command.argv[1] == "4"
                                    and command.argv == phases[0].argv and not command.products for command in phases))
                edit = self.fixture.replace(mutation.before, mutation.after, 1)
                before, after = json.loads(self.fixture), json.loads(edit)
                before["states"][2]["requested"]["#bigint"] = "0"
                self.assertEqual(before, after)
                self.assertEqual(sum(a != b for a, b in zip(self.fixture, edit, strict=True)), 1)
            for label in ("none-build-replay", "none-test-desktopimageTests", f"{SPEED}-test-replayTests",
                          f"{SPEED}-fixture-restored"):
                with self.subTest(omitted=label), self.assertRaisesRegex(Rejected, "ordered owner command"):
                    self.check_plan(replace(plan, commands=tuple(c for c in plan.commands if c.label != label)))
            for bad in (replace(plan, commands=plan.commands + plan.commands[:1]),
                        replace(plan, commands=(*plan.commands[1:6], plan.commands[0], *plan.commands[6:])),
                        replace(plan, mutations=plan.mutations[:1]), replace(plan, probe_modes=("none",)),
                        replace(plan, preflights=plan.preflights[:1])):
                with self.assertRaises(Rejected):
                    self.check_plan(bad)

    def test_shortened_or_substituted_native_roster_refuses(self):
        with patch.dict(os.environ, ODIN_CHECK_RELEASE=""):
            self.owner_plan()
            roster = self.review["rosters"]["byMode"]["none"]["desktopimage"]
            for names in (roster[:-1], [*roster[:-1], "desktopimage.wrong"]):
                self.review["rosters"]["byMode"]["none"]["desktopimage"] = names
                with self.assertRaisesRegex(Rejected, "wrong reviewed native roster"):
                    check.owner_plan(self.root, self.plan, ("none",), self.review, self.mutations)

    def test_duplicate_mutation_anchor_refuses(self):
        source = self.mutations / "none/fixture.itf.json"
        binary = self.root / "none/desktop-image-replay"
        with self.assertRaisesRegex(Rejected, "anchor is not unique"):
            check._mutation_plan(binary, source, self.fixture + self.fixture, "none")

    def test_direct_dispatch_requires_prepared_mode_and_private_fixture(self):
        with (patch.dict(os.environ, ODIN_CHECK_RELEASE=""),
              patch.object(check, "read_checkout", return_value=((), self.fixture))):
            plan = self.owner_plan()
            source = self.mutations / "none/fixture.itf.json"

            def construct():
                return check.OrderedDispatch(self.root, revision="synthetic", inputs=(VECTOR,), plan=plan,
                                             review=self.review, mutations_root=self.mutations)

            with self.assertRaises((OSError, Rejected)):
                construct()
            self.assertFalse((self.root / "current").exists())
            self.assertEqual(check.prepare_mode(self.root, "none", self.mutations, self.fixture), source)
            source.chmod(0o644)
            with self.assertRaises(Rejected):
                construct()
            self.assertFalse((self.root / "current").exists())
            source.chmod(0o600)
            source.write_bytes(b"x" * (MAX_BYTES + 1))
            with self.assertRaisesRegex(Rejected, "invalid evidence file"):
                construct()
            self.assertFalse((self.root / "current").exists())
            source.write_bytes(b"wrong clean bytes")
            with self.assertRaisesRegex(Rejected, "differs from the clean fixture"):
                construct()
            source.write_bytes(self.fixture)
            owner = construct()
            self.assertEqual(owner.product_dir("image-directed"), self.root / "current/products/directed")
            self.assertEqual(owner.product_dir("image-random"), self.root / "current/products/random")
            order = owner._order
            self.assertLess(order.index(("version", "none")), order.index(("commands", "none-build-replay")))
            self.assertLess(order.index(("aliases", "aliases")), order.index(("commands", "none-held-directed-0")))
            self.assertLess(order.index(("commands", "none-image-random-999")), order.index(("probes", "none")))
            self.assertEqual(order[order.index(("probes", "none")) + 1], ("commands", "none-fixture-baseline"))

    def test_bound_imports_are_revision_checked_and_passed_as_pinned_dispatch_inputs(self):
        imports = [HERE / name for name in ("alias_capture.py", "corpus_compare.py", "review_schema_v1.py")]
        files = tuple(str(path.relative_to(ROOT)) for path in (*imports, HERE / "replay_test.odin"))
        self.assertTrue(set(files) <= set(check.BOUND_FILES))
        revision = "1" * 40

        def git_show(checkout, action, spec):
            self.assertEqual((checkout, action), (ROOT, "show"))
            commit, path = spec.split(":", 1)
            self.assertEqual(commit, revision)
            return (ROOT / path).read_bytes()

        with (patch.dict(os.environ, ODIN_CHECK_RELEASE=""), patch.object(check, "BOUND_FILES", files),
              patch.object(check, "git", side_effect=git_show)):
            plan = self.owner_plan()
            check.prepare_mode(self.root, "none", self.mutations, self.fixture)
            owner = check.OrderedDispatch(self.root, revision=revision, inputs=(VECTOR,), plan=plan,
                                          review=self.review, mutations_root=self.mutations)
            actual = {item["operand"]: item for item in owner._inputs}
            for path in imports:
                self.assertIs(actual[str(path)]["pinned"], True)
                self.assertEqual(actual[str(path)]["file"]["sha256"], digest(path.read_bytes()))
            with (patch.object(check, "git", side_effect=lambda root, action, spec:
                              b"changed" if spec.endswith("corpus_compare.py") else git_show(root, action, spec)),
                  self.assertRaisesRegex(Rejected, "checked source drift")):
                check.read_checkout(ROOT, revision)

    def test_journal_rejects_skips_repeats_and_crossed_operations(self):
        def fake_produce(owner, label):
            owner._done["producers"][label] = {"label": label, "argv": list(owner._producers[label].argv)}

        with (patch.dict(os.environ, ODIN_CHECK_RELEASE=""),
              patch.object(check, "read_checkout", return_value=((), self.fixture)),
              patch.object(check.dispatch.Dispatch, "produce", fake_produce)):
            storage = self.mutations
            for i, wrong in enumerate((("produce", "image-check"), ("produce", "image-random"),
                          ("invoke", "none-held-directed-0"), ("mutate", "fixture"))):
                run = self.root / wrong[1]
                check.dispatch._mkdir(run)
                self.mutations = storage / f"case-{i}"
                check.dispatch._mkdir(self.mutations)
                plan = self.owner_plan(run=run)
                check.prepare_mode(run, "none", self.mutations, self.fixture)
                owner = check.OrderedDispatch(run, revision="synthetic", inputs=(VECTOR,), plan=plan,
                                              review=self.review, mutations_root=self.mutations)
                owner.produce("image-check")
                self.assertTrue((run / "current/journal/0.json").exists())
                with self.assertRaises(Rejected):
                    getattr(owner, wrong[0])(wrong[1])
                with self.assertRaises(Rejected):
                    owner.finish()
                self.assertEqual(len(list((run / "current/journal").iterdir())), 1)
                self.assertFalse((run / "current/completion.json").exists())

    def test_journal_includes_nested_mutation_calls_and_checks_manifest(self):
        dispatch = check.dispatch
        run = self.root / "run"
        mutations = self.root / "mutations"
        for directory in (run, mutations):
            dispatch._mkdir(directory)
        api = dispatch._record_check

        def fake_record_check(record, mutable=()):
            if record["label"] != "image-check":
                api(record, mutable)

        def fake_produce(owner, label):
            dispatch._mkdir(owner.directory / "restore" / label)
            owner._done["producers"][label] = {"label": label, "argv": list(owner._producers[label].argv),
                                                "products": []}

        def fake_foreground(command, directory):
            self.assertEqual(source.read_bytes(), b"0" if command.exit else b"1")
            first, = command.lines
            raw = first + "\n"
            if command.exit:
                raw += "expected 0\nactual   1\n"
            log = dispatch._write(directory / "child.log", raw.encode())
            record = {"exit": command.exit, "state": "exited", "log": log}
            dispatch._write(directory / "outcome.json", dispatch._json(record))
            return record

        with patch.dict(os.environ, ODIN_CHECK_RELEASE=""):
            source = check.prepare_mode(run, "none", mutations, b"1")
            binary = run / "none/desktop-image-replay"
            dispatch._write(binary, b"fixture executable marker")
            binary.chmod(0o700)
            head = json.dumps(str(source), ensure_ascii=False) + " row 2: divergence at requested"
            phases = tuple(check.Command(label, (str(binary), "4", str(source)), ROOT, (), (source,),
                                         180, exit=status, select=selection, lines=(line,))
                           for label, status, selection, line in (
                               ("baseline", 0, ".*", "Replayed 1 traces and 4 rows"),
                               ("mutant", 1, ".*divergence at requested", head),
                               ("restored", 0, ".*", "Replayed 1 traces and 4 rows")))
            mutation = dispatch.Mutation("fixture", ("baseline",), ("mutant",), ("restored",),
                                         source=source, before=b"1", after=b"0")
            plan = check.Plan(check.formal_plan(self.plan)[:1], phases, (mutation,))
            # Exercise real Dispatch invoke, mutate and finish with fake producer and process boundaries.
            with (patch.object(check, "check_plan", return_value=("none",)),
                  patch.object(check, "read_checkout", return_value=((), b"1")),
                  patch.object(dispatch.Dispatch, "_plan_products"),
                  patch.object(dispatch.Dispatch, "product_dir", side_effect=lambda label:
                               run / "current/products" / check.LANES[label]),
                  patch.object(dispatch.Dispatch, "produce", fake_produce),
                  patch.object(dispatch, "_record_check", fake_record_check),
                  patch.object(dispatch, "_foreground", fake_foreground)):
                owner = check.OrderedDispatch(run, revision="synthetic", inputs=(VECTOR,), plan=plan,
                                              review={}, mutations_root=mutations)
                owner.produce("image-check")
                owner.mutate("fixture")
                result = owner.finish()
                manifest = json.loads(Path(result["path"]).read_bytes())
                self.assertEqual(source.read_bytes(), b"1")
                self.assertEqual([entry["label"] for entry in manifest["commands"]],
                                 ["baseline", "mutant", "restored"])
                self.assertEqual([json.loads((run / "current/journal" / f"{i}.json").read_bytes())["phase"]
                                  for i in range(5)], ["producers", "commands", "commands", "commands", "mutations"])
                manifest["commands"][1]["exit"] = 0
                with self.assertRaisesRegex(Rejected, "journal differs from manifest"):
                    owner._check_journal(manifest)


class HistoricalTest(ScratchTest):
    def records(self):
        plan = expected_inventory()
        runs = tuple(entry.case.name.removesuffix(".itf.json") for entry in plan.directed)
        archive = "/historical/image"
        streams = {
            "image3-check.log": b"", "image3-directed.log": b"directed\n", "image3-sim.log": b"sim\n",
            "directed.out": b"Replayed 107 traces and 3620 rows\n", "directed.err": b"",
            "sim.out": b"Replayed 1000 traces and 81000 rows\n", "sim.err": b"",
        }
        source = dict(commit=SOURCE_REVISION, pin=HISTORICAL_PIN, raven=HISTORICAL_RAVEN_SHA,
                      module="desktopimage", model=MODEL, modelSha256=MODEL_SHA, imports=[],
                      expected={"directed": list(runs)}, logdir=archive, traces={},
                      commands={
                          "check": ["raven", "quint", "check", MODEL],
                          "directed": ["quint", "test", MODEL, "--main", "desktopimage", "--match", "_run$",
                                       "--backend", "rust", "--seed=12345", "--out-itf",
                                       f"{archive}/directed/{{test}}.itf.json"],
                          "sim": ["quint", "run", MODEL, "--main", "desktopimage", "--init", "init", "--step",
                                  "step", "--invariant", "safe", "--max-samples=1000", "--max-steps=80",
                                  "--backend", "rust", "--seed=12345", "--verbosity=1", "--n-traces=1000",
                                  "--out-itf", f"{archive}/sim/{{seq}}.itf.json"],
                      },
                      steps={lane: {"log": f"/historical/image3-{lane}.log", "exit": 0, "status": "passed",
                                    "sha256": digest(streams[f"image3-{lane}.log"])}
                             for lane in ("check", "directed", "sim")})
        alias = {"corpora": {}, "errors": []}
        batch = dict(revision=CONSUMER_REVISION, consumer=BATCH_SHA, pin=HISTORICAL_PIN,
                     model=MODEL_SHA, executions=[], inventory={})
        lexical = []
        for lane, logical in (("directed", "directed"), ("sim", "random")):
            directory = f"{archive}/{lane}"
            entries = getattr(plan, logical)
            rows = sum(entry.case.rows for entry in entries)
            files = {entry.case.name: dict(rows=entry.case.rows, fileSha256=entry.file_sha256,
                                          rowsSha256=entry.rows_sha256) for entry in entries}
            alias["corpora"][lane] = dict(directory=directory, files=files, traceCount=len(files),
                                          validatedTraces=len(files), rows=rows, edges=rows - len(files),
                                          **{key: digest(canonical({name: item[key] for name, item in files.items()}))
                                             for key in ("fileSha256", "rowsSha256")})
            batch["inventory"][lane] = {f"{directory}/{name}": item["rows"] for name, item in files.items()}
            batch["executions"].append(dict(suite=lane, exit=0, stdout=f"/historical/{lane}.out",
                                            stderr=f"/historical/{lane}.err",
                                            stdoutSha256=digest(streams[f"{lane}.out"]),
                                            stderrSha256=digest(streams[f"{lane}.err"])))
            for name, item in sorted(files.items()):
                source["traces"][f"{lane}/{name}"] = item["fileSha256"]
                lexical.append(f"{logical}\t{name}\t{item['rows']}\t{item['fileSha256']}\t{item['rowsSha256']}\n")
        return source, alias, batch, "".join(lexical).encode(), streams

    def test_historical_join_refuses_inconsistent_pinned_ledgers(self):
        model = (ROOT / MODEL).read_bytes()
        for case in ("good", "raven", "bool", "path", "lexical", "duplicate", "frozen", "log"):
            with self.subTest(case=case):
                source, alias, batch, lexical, streams = self.records()
                if case == "raven":
                    source["raven"] = "0" * 64
                if case == "bool":
                    alias["corpora"]["sim"]["files"]["0.itf.json"]["rows"] = True
                if case == "path":
                    alias["corpora"]["sim"]["directory"] += "/."
                if case == "lexical":
                    lexical = VECTOR.read_bytes()
                if case == "frozen":
                    name = "0.itf.json"
                    files = alias["corpora"]["sim"]["files"]
                    files[name]["fileSha256"] = source["traces"][f"sim/{name}"] = "0" * 64
                    alias["corpora"]["sim"]["fileSha256"] = digest(canonical({
                        path: entry["fileSha256"] for path, entry in files.items()}))
                    lexical = lexical.replace(expected_inventory().random[0].file_sha256.encode(), b"0" * 64)
                source_raw, alias_raw = canonical(source), canonical(alias)
                if case == "duplicate":
                    alias_raw = b'{"errors":[],' + alias_raw[1:]
                batch.update(sourceLedger=digest(source_raw), rowLedger=digest(alias_raw))
                ledgers = {"image3.json": source_raw, "imgalias3.json": alias_raw,
                           "imrun2-inventory.json": canonical(batch), "imcust182.tsv": lexical}
                if case == "log":
                    streams["sim.err"] = b"unexpected"
                for name, raw in (ledgers | streams).items():
                    (self.root / name).write_bytes(raw)
                with patch.dict(PINS, {name: digest(raw) for name, raw in ledgers.items()}):
                    if case == "good":
                        marks, report = check.historical(self.root, model)
                        self.assertEqual(len(marks), 11)
                        self.assertEqual(len(report["provenanceGaps"]), 3)
                        self.assertEqual(report["vector"]["sha256"], VECTOR_SHA)
                    else:
                        with self.assertRaises(Rejected):
                            check.historical(self.root, model)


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
