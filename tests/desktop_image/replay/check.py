"""Run the ordinary desktop image retained-corpus diagnostic under custody."""
import argparse
from contextlib import contextmanager
from copy import deepcopy
from dataclasses import asdict, dataclass
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tomllib

from inventory import (HELD, HERE, LANES, LIVE, MAX_BYTES, MODEL, ROOT, VECTOR, VECTOR_SHA, Command, Input,
                       Inventory, Rejected, _require, canonical_operand, commands,
                       environment, expected_inventory, inventory, live_commands, producers)
import check_modes
import proof_dispatch as dispatch

from derive_inventory import HEX, PINS, canonical, decode, digest, model_runs, origin, reconstruct
from held import Archive, Mark, custody, directory, identity, read, recheck, sync_directory
import probes
import alias_capture
import link_capture
from corpus_compare import _rows
from review_index import load_index
import review_schema_v1 as schema


LOG_LIMIT = 16 * 1024 * 1024
GIT_ENV = {"PATH": os.defpath, "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
           "GIT_CONFIG_GLOBAL": os.devnull, "GIT_OPTIONAL_LOCKS": "0"}
REFUSALS = {"malformed-json", "duplicate-key", "trace.states row count", "trace.vars",
            "row.#meta.index", "requested", "row"}
SOURCE_SPELLINGS = {
    "directed": {MODEL, f"{MODEL}::{{test}}", f"{MODEL} {{test}}"},
    "random": {MODEL},
}
BOUND_FILES = (
    MODEL, "mise.toml", "scripts/check_modes.py", "tests/proof_dispatch.py", "tests/native_tests.py",
    "tests/desktop_delivery/image/alias_evidence.py", "tests/parallel/pool.py",
    *(f"scripts/migration/{name}.py" for name in (
        "formal_origin", "formal", "formal_evidence", "formal_toolhash", "formal_transcripts",
        "run_checks", "run_workflow",
    )),
    *(str(path.relative_to(ROOT)) for path in (
        HERE / "check.py", HERE / "held.py", HERE / "inventory.py", HERE / "derive_inventory.py",
        HERE / "probes.py", HERE / "alias_capture.py", HERE / "corpus_compare.py", HERE / "link_capture.py",
        HERE / "review_index.py", HERE / "review_schema_v1.py", VECTOR, HERE / "main.odin", HERE / "wire.odin",
        HERE / "compare.odin", HERE / "replay_test.odin",
    )),
)

# Qualified roster of the current odin/desktopimage package.
IMAGE_TESTS = (
    "desktopimage.image_command_output_complete_goldens",
    "desktopimage.image_command_output_denial_help_and_presence",
    "desktopimage.image_command_output_preserves_partial_recovery_and_missing_evidence",
    "desktopimage.image_command_output_rejects_malformed_projections",
    "desktopimage.image_command_output_completion_and_exit_precedence",
    "desktopimage.image_command_output_bad_manifest_width_takes_usage_precedence",
    "desktopimage.image_command_accepts_only_the_documented_forms",
    "desktopimage.image_command_refuses_malformed_words_and_pins",
    "desktopimage.image_command_denies_present_dry_run_and_requires_matching_completion",
    "desktopimage.image_command_matches_grant_fields_and_signing_syntax",
    "desktopimage.image_command_refuses_foreign_authority_and_fixture_namespace",
    "desktopimage.image_command_produce_refuses_substituted_pins_and_signing",
    "desktopimage.image_inventory_exact_paths_bytes_and_modes",
    "desktopimage.image_inventory_exact_ticket_representation",
    "desktopimage.image_manifest_canonical_release_and_attribute_layout",
    "desktopimage.image_manifest_rejects_rehashed_wire_corruption",
    "desktopimage.image_manifest_rejects_foreign_authority_and_evidence",
    "desktopimage.image_manifest_binds_handoff_and_refuses_fixture_namespace",
    "desktopimage.image_manifest_allocation_failure_returns_no_candidate",
    "desktopimage.six_negative_controls_break_independent_claims",
    "desktopimage.release_receipts",
    "desktopimage.invalid_commands_are_disabled",
    "desktopimage.disabled_completions_record_refusals",
    "desktopimage.every_boundary_fences_failed_and_uncertain_invocations",
    "desktopimage.source_and_keychain_disagreements_stop_before_later_effects",
    "desktopimage.mount_recovery_and_move_quarantine",
    "desktopimage.post_staple_bytes_and_review_remain_bound",
)


@dataclass(frozen=True)
class Plan:
    producers: tuple[dispatch.Producer, ...]
    commands: tuple[Command, ...]
    mutations: tuple[dispatch.Mutation, ...]
    preflights: tuple[Command, ...] = ()
    probe_modes: tuple[str, ...] = ()


def formal_plan(plan: Inventory) -> tuple[dispatch.Producer, ...]:
    return (
        dispatch.Producer("image-check", ("raven", "quint", "check", MODEL)),
        *producers(plan),
        dispatch.Producer("image-safe", ("raven", "quint", "verify", MODEL, "--invariant", "safe")),
        *(dispatch.Producer(step, ("raven", "quint", "refute", MODEL, "safe", "--step", step))
          for step in ("outerFirst", "skipAppTicket", "reuseAppAcceptance", "hashBeforeStaple",
                       "acceptForeignManifest", "publishAfterFailure")),
    )


def _build_target(target):
    targets = {
        "replay": (HERE, "desktop-image-replay", "dependencies.json"),
        "desktopimageTests": (ROOT / "odin/desktopimage", "desktopimage-tests", "desktopimageTests-dependencies.json"),
        "replayTests": (HERE, "desktop-image-replay-tests", "replayTests-dependencies.json"),
    }
    _require(type(target) is str and target in targets, f"unknown image build target: {target!r}")
    return targets[target]


def _build_slot(directory, target, *, capture=False):
    package, binary, graph = _build_target(target)
    root = directory / "slots" / target if capture else directory / "tmp"
    return package, link_capture.Slot(root, directory / binary, directory / graph, root / "link.d")


def build_command(compiler: Path, package: Path, mode: str, target: str,
                  slot: link_capture.Slot, inputs: tuple[Input, ...], extra: tuple[str, ...] = ()) -> Command:
    _require(mode in check_modes.given(("none", "speed")) and slot.binary.parent.name == mode,
             f"wrong image build mode or directory: {mode!r}")
    expected_package, expected_slot = _build_slot(slot.binary.parent, target, capture=bool(extra))
    _require(package == expected_package and slot == expected_slot, "wrong image build package or slot")
    flags = () if target == "replay" else ("-build-mode:test", "-define:ODIN_TEST_THREADS=1",
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", dispatch.native_tests.STATE_LOG)
    env = environment(slot.binary.parent)
    outputs = (slot.binary, slot.graph)
    if extra:
        _require(extra == link_capture.capture_flags(slot), "unexpected capture flags")
        env = tuple((key, str(slot.root) if key in ("TMPDIR", "TMP", "TEMP") else value) for key, value in env)
        outputs += (slot.dep,)
    return Command(f"{mode}-build-{target}",
                   (*_build_argv(compiler, package, mode, slot.binary, slot.graph, flags), *extra),
                   ROOT, env, inputs, 180, outputs=outputs, mode=mode)


def owner_plan(run: Path, plan: Inventory, modes: tuple[str, ...],
               review: dict, mutations_root: Path) -> Plan:
    """Expand independently validated build, roster and diagnostic records."""
    _require(modes == check_modes.select(("none", "speed")), "wrong selected owner modes")
    canonical_operand(run)
    canonical_operand(mutations_root)
    _require(not mutations_root.is_relative_to(ROOT) and not mutations_root.is_relative_to(run)
             and not run.is_relative_to(mutations_root), "mutation storage overlaps owner evidence")
    formal = formal_plan(plan)
    builds, rosters, diagnostic = (review[name] for name in ("builds", "rosters", "diagnostic"))
    schema.Pins().group(builds["toolchain"], "builds.toolchain", minimum=1)
    compiler = path_value(builds["compiler"]["path"])
    toolchain = pins({entry["path"]: entry["sha256"] for entry in builds["toolchain"]})
    _require(compiler.name == "odin" and toolchain.get(compiler) == builds["compiler"]["sha256"]
             and compiler in toolchain, "compiler missing from reviewed toolchain")
    version = builds["compilerVersion"]
    configured = tomllib.loads((ROOT / "mise.toml").read_text())["tools"]["odin"]
    _require(version == configured and re.fullmatch(r"dev-[0-9]{4}-[0-9]{2}", version),
             "compiler version differs from checkout pin")
    _require(set(builds["byMode"]) == set(rosters["byMode"]) == set(modes),
             "review must cover each selected mode")
    probe_source = rosters["probeSource"]
    _require(probe_source["path"] == str(HERE / "probes.py"), "wrong probe source")
    read(HERE / "probes.py", expected=probe_source["sha256"], cap=LOG_LIMIT)
    _, raw = read(HERE / "replay_test.odin", cap=LOG_LIMIT)
    fixture = probes.fixture(raw.decode("utf-8"))
    pinned_fixture = rosters["probeFixture"]
    _, reviewed_fixture = read(path_value(pinned_fixture["path"]), expected=pinned_fixture["sha256"])
    _require(fixture == reviewed_fixture, "wrong clean fixture pin")
    schema.literals(rosters["controls"], ("name", "count", "exit", "site", "row", "field"),
                    schema.CONTROLS, "rosters.controls")
    schema.literals(rosters["guards"], ("effect", "observation", "afterFailure", "admit", "match", "claim"),
                    schema.GUARDS, "rosters.guards")
    refusals = diagnostic["refusal"]
    _require(type(refusals) is dict and refusals.keys() == REFUSALS
             and all(type(value) is str and value and not any(c in value for c in "\r\n\0")
                     for value in refusals.values()), "missing reviewed exact native refusal diagnostics")
    roster, mutations, preflights = [], [], []
    for mode in modes:
        directory = run / mode
        binary = directory / "desktop-image-replay"
        env = environment(directory)
        preflights.append(Command(f"{mode}-version", (str(compiler), "version"), ROOT, env,
                                  (Input(compiler, toolchain[compiler]),), 30, mode=mode))
        reviewed_names = rosters["byMode"][mode]
        for target in ("replay", "desktopimageTests", "replayTests"):
            package, slot = _build_slot(directory, target)
            closure = builds["byMode"][mode][target]["dependencies"]
            bindings = {}
            for group in (toolchain, *(pins(closure[key]) for key in ("source_files", "load_files"))):
                for path, sha in group.items():
                    _require(bindings.setdefault(path, sha) == sha, f"conflicting build input pin: {path}")
            inputs = tuple(Input(path, sha) for path, sha in sorted(bindings.items()))
            roster.append(build_command(compiler, package, mode, target, slot, inputs))
            if target != "replay":
                output = slot.binary
                key, expected = (("desktopimage", IMAGE_TESTS) if target == "desktopimageTests"
                                 else ("replay", schema.REPLAY_TESTS))
                names = tuple(reviewed_names[key])
                _require(len(names) == len(expected) and set(names) == set(expected),
                         f"wrong reviewed native roster: {mode}/{key}")
                roster.append(Command(f"{mode}-test-{target}", (str(output),), ROOT, env,
                                      (output,), 180, mode=mode, tests=names, unfiltered=True))
        for label in HELD:
            lane = LANES[label]
            cases = tuple(entry.case for entry in getattr(plan, lane))
            roster.extend(commands(binary, directory / "snapshots" / lane, label, cases, mode))
        roster.extend(live_commands(run, plan, mode))
        source = mutations_root / mode / "fixture.itf.json"
        phases, mutation = _mutation_plan(binary, source, fixture, mode)
        roster.extend(phases)
        mutations.append(mutation)
    return Plan(formal, tuple(roster), tuple(mutations), tuple(preflights), modes)


def _mutation_plan(binary, source, fixture, mode):
    canonical_operand(source)
    prefix = b'{"#meta":{"index":2},"op":"complete","reply":"refused","requested":{"#bigint":'
    before, after = prefix + b'"1"}', prefix + b'"0"}'
    _require(fixture.count(before) == 1, "mutation anchor is not unique")
    first = json.dumps(str(source), ensure_ascii=False) + " row 2: divergence at requested"
    phases = tuple(Command(
        f"{mode}-fixture-{phase}", (str(binary), "4", str(source)), ROOT, environment(binary.parent),
        (source,), 180, mode=mode, exit=status, select=re.escape(first) if status else ".*",
        lines=(first if status else "Replayed 1 traces and 4 rows",),
    ) for phase, status in (("baseline", 0), ("mutant", 1), ("restored", 0)))
    return phases, dispatch.Mutation(f"{mode}-fixture", *((command.label,) for command in phases),
                                     source=source, before=before, after=after)


def check_plan(run: Path, plan: Plan, *, review, mutations_root):
    modes = check_modes.select(("none", "speed"))
    _require(type(plan) is Plan and all(type(group) is tuple for group in (
        plan.producers, plan.commands, plan.mutations, plan.preflights, plan.probe_modes)),
        "expected an immutable owner plan")
    # Derive the complete roster from the frozen inventory and independent
    # review inputs. Candidate commands supply neither positions nor operands.
    expected = owner_plan(run, expected_inventory(), modes, review, mutations_root)
    _require(len(plan.producers) == len(expected.producers), "wrong formal producer plan length")
    for position, (actual, required) in enumerate(zip(plan.producers, expected.producers, strict=True)):
        _require(type(actual) is dispatch.Producer and actual == required,
                 f"wrong formal producer plan at {position}: {required.label}")
    _require(len(plan.commands) == len(expected.commands), "wrong ordered owner command plan length")
    for position, (actual, required) in enumerate(zip(plan.commands, expected.commands, strict=True)):
        _require(type(actual) is Command and actual == required
                 and type(actual.exit) is int and type(actual.timeout) is int
                 and type(actual.unfiltered) is bool,
                 f"wrong ordered owner command plan at {position}: {required.label}")
    _require(plan.mutations == expected.mutations, "wrong ordered owner mutation plan")
    _require(plan.preflights == expected.preflights and plan.probe_modes == expected.probe_modes
             and all(type(command.exit) is int and type(command.timeout) is int
                     and type(command.unfiltered) is bool for command in plan.preflights),
             "wrong ordered owner auxiliary plan")
    return modes


def prepare_mode(run: Path, mode: str, mutations_root: Path, fixture: bytes) -> Path:
    _require(mode in check_modes.select(("none", "speed")), "unknown preparation mode")
    canonical_operand(run)
    canonical_operand(mutations_root)
    _require(not mutations_root.is_relative_to(ROOT) and not mutations_root.is_relative_to(run)
             and not run.is_relative_to(mutations_root), "mutation storage overlaps owner evidence")
    dispatch._directory(run)
    dispatch._directory(mutations_root)
    target = mutations_root / mode
    directory = run / mode
    dispatch._mkdir(directory)
    for child in ("home", "tmp", "logs", "home/config", "home/data", "home/cache", "home/state"):
        dispatch._mkdir(directory / child)
    dispatch._mkdir(target)
    source = target / "fixture.itf.json"
    dispatch._write(source, fixture)
    return source


class OrderedDispatch(dispatch.Dispatch):
    """Record calls in execution order alongside Dispatch's keyed receipts."""

    def __init__(self, run: Path, *, revision: str, inputs, plan: Plan, review, mutations_root):
        modes = check_plan(run, plan, review=review, mutations_root=mutations_root)
        dispatch._directory(run)
        for mode in modes:
            dispatch._directory(run / mode)
        self._bound, self._fixture = read_checkout(ROOT, revision)
        self._preflights = {command.mode: command for command in plan.preflights}
        if self._preflights:
            dispatch._directory(mutations_root)
        self._review = deepcopy(review)
        for mutation in plan.mutations:
            _require(mutation.source is not None and not mutation.source.is_relative_to(run),
                     f"mutation must use a private source outside the run: {mutation.label}")
            dispatch._directory(mutation.source.parent)
            _, raw = dispatch._read(mutation.source, data=True, private=True, limit=MAX_BYTES)
            if plan.preflights:
                _require(raw == self._fixture, "mutation source differs from the clean fixture")

        self._order = [("producers", producer.label) for producer in plan.producers]
        labels = tuple(command.label for command in plan.commands)
        for label in labels:
            self._order.append(("commands", label))
        self._alias_mode = modes[0]
        self._auxiliary = {}
        self._comparison_inputs = None
        self._mutation_starts = {}
        previous_end = 0
        for mutation in plan.mutations:
            phases = (*mutation.baseline, *mutation.mutant, *mutation.restored)
            _require(all((mutation.baseline, mutation.mutant, mutation.restored)) and phases[0] in labels,
                     f"missing ordered mutation phases: {mutation.label}")
            start = labels.index(phases[0])
            _require(start >= previous_end and labels[start:start + len(phases)] == phases,
                     f"out-of-order or noncontiguous mutation: {mutation.label}")
            previous_end = start + len(phases)
            self._mutation_starts[mutation.label] = phases[0]
            end = self._order.index(("commands", phases[-1]))
            self._order.insert(end + 1, ("mutations", mutation.label))
        for mode in modes:
            mode_commands = [command for command in plan.commands if command.mode == mode]
            if mode in self._preflights:
                index = self._order.index(("commands", mode_commands[0].label))
                self._order.insert(index, ("version", mode))
            corpus = [command for command in mode_commands
                      if command.products or command.label.startswith(
                          tuple(f"{mode}-{lane}-" for lane in HELD))]
            if corpus:
                binary = str(run / mode / "desktop-image-replay")
                first = next(command.label for command in mode_commands if command.argv[0] == binary)
                index = self._order.index(("commands", first))
                boundary = ("aliases", "aliases") if mode == self._alias_mode else ("comparison", mode)
                self._order.insert(index, boundary)
            if mode in plan.probe_modes:
                index = self._order.index(("commands", self._mutation_starts[f"{mode}-fixture"]))
                self._order.insert(index, ("probes", mode))

        shared = tuple(dict.fromkeys((*inputs, *(Input(mark.path, mark.sha256) for mark in self._bound))))
        super().__init__(run / "current", checkout=ROOT, owner="verify:desktop-image-replay",
                         revision=revision, inputs=shared, producers=plan.producers,
                         commands=plan.commands, mutations=plan.mutations)
        for label in LIVE:
            _require(self.product_dir(label) == run / "current" / "products" / LANES[label],
                     f"wrong Dispatch product directory: {label}")
        self._journal = self.directory / "journal"
        dispatch._mkdir(self._journal)
        self._entries = []
        self._failed = False
        self._binary_marks = {}
        self._built_marks = {}

    def _expect(self, phase, label):
        ordinal = len(self._entries)
        _require(not self._closed and not self._failed and self._order[ordinal:ordinal + 1] == [(phase, label)],
                 f"unexpected ordered dispatch at {ordinal}: {phase}/{label}")

    @contextmanager
    def _record(self, phase, label):
        try:
            self._expect(phase, label)
            yield
            ordinal = len(self._entries)
            record = self._done[phase][label] if phase in self._done else self._auxiliary[phase, label]
            entry = {"ordinal": ordinal, "phase": phase, "record": record}
            descriptor = dispatch._write(self._journal / f"{ordinal}.json", dispatch._json(entry))
            self._entries.append(descriptor)
        except BaseException:
            self._failed = True
            raise

    def produce(self, label):
        with self._record("producers", label):
            super().produce(label)
            producer = self._producers[label]
            argv = [arg.replace("{output}", str(self.directory / "restore" / label))
                    for arg in producer.argv]
            _require(self._done["producers"][label]["argv"] == argv, f"wrong producer argv: {label}")

    def invoke(self, label):
        with self._record("commands", label):
            command = self._commands[label]
            if self._preflights:
                self._recheck_consumer_binary(command)
            super().invoke(label)
            self._check_invocation(command, self._done["commands"][label])

    def capture_aliases(self, *, archive, profile, raven, sources, historical, historical_root,
                        interpreter, script):
        """Compare the first mode and run both aliases at the ordered boundary."""
        with self._record("aliases", "aliases"):
            self._current()
            current = {label: self._done["producers"][label] for label in LIVE}
            record = alias_capture.capture(
                self.directory.parent, self._alias_mode, archive, profile, revision=self.revision,
                raven=raven, sources=sources, historical=historical, historical_root=historical_root,
                interpreter=interpreter, script=script, current=current, foreground=foreground)
            self._current()
            self._comparison_inputs = (archive, profile, raven, dict(sources))
            self._auxiliary["aliases", "aliases"] = record
        return record.copy()

    def compare_mode(self, mode):
        with self._record("comparison", mode):
            self._current()
            archive, profile, raven, sources = self._comparison_inputs
            current = {label: self._done["producers"][label] for label in LIVE}
            record = alias_capture.compare_mode(
                self.directory.parent, mode, archive, profile, revision=self.revision,
                raven=raven, sources=sources, current=current)
            self._current()
            self._auxiliary["comparison", mode] = record
        return record.copy()

    def preflight(self, mode):
        with self._record("version", mode):
            self._current()
            command = self._preflights[mode]
            before = [dispatch._resolved(item) for item in command.inputs]
            folder = self.directory.parent / mode / "version"
            outcome = foreground(command, folder, [])
            verify_version(command, self._review["builds"]["compilerVersion"], outcome)
            for entry in before:
                dispatch._check_input(entry)
            self._current()
            self._auxiliary["version", mode] = {
                "inputs": before, "outcome": foreground_outcome(folder, outcome),
                "streams": [outcome[key] for key in ("stdout", "stderr")],
            }

    def probe_mode(self, mode):
        with self._record("probes", mode):
            self._current()
            directory = self.directory.parent / mode
            path = directory / "desktop-image-replay"
            mark, _ = read(path, cap=256 * 1024 * 1024)
            self._check_built_executable(path, mark.sha256)
            records = []
            run_probes(self._fixture, ROOT, mark, mode, directory, self._review["diagnostic"]["refusal"], records)
            cases = probes.probes(self._fixture)
            _require(len(records) == len(cases) == 21, "incomplete auxiliary probe set")
            self._current()
            evidence = []
            for record, probe in zip(records, cases, strict=True):
                label = f"{mode}-probe-{probe.name}"
                path = directory / "probes" / f"{probe.name}.itf.json"
                _require(record["command"]["label"] == label, "wrong auxiliary probe order")
                fixture, _ = read(path, expected=digest(probe.raw), private=True)
                evidence.append({
                    "outcome": foreground_outcome(directory / "logs" / label, record),
                    "streams": [record[key] for key in ("stdout", "stderr")],
                    "fixture": {"path": str(path), "sha256": fixture.sha256, "length": fixture.identity[6]},
                })
            self._auxiliary["probes", mode] = evidence

    def _recheck_consumer_binary(self, command):
        path = Path(command.argv[0])
        if command.tests or path == self.directory.parent / command.mode / "desktop-image-replay":
            _require(path in self._built_marks, f"missing build for executable: {path}")
            mark = self._built_marks[path]
            _require(identity(path.lstat()) == mark.identity, f"built executable identity changed: {path}")

    def _check_built_executable(self, path, sha):
        mark = self._built_marks[path]
        _require(mark.sha256 == sha and identity(path.lstat()) == mark.identity,
                 f"executable differs from its mode build: {path}")

    def _check_invocation(self, command, record):
        expected = {"label": command.label, "argv": command.argv, "cwd": str(command.cwd),
                    "environment": {key: digest(value.encode()) for key, value in command.env},
                    "mode": command.mode, "timeout": command.timeout, "expectedExit": command.exit,
                    "tests": command.tests, "unfiltered": command.unfiltered, "select": command.select,
                    "lines": command.lines, "state": "exited", "exit": command.exit}
        _require(type(record["exit"]) is int and all(record[key] == value for key, value in expected.items()),
                 f"invocation differs from plan: {command.label}")
        executable, *inputs = record["inputs"]
        _require(len(inputs) == len(command.inputs)
                 and all(item["operand"] == str(dispatch._operand(pinned))
                         and (type(pinned) is not Input or item["pinned"] is True
                              and item["file"]["sha256"] == pinned.sha256)
                         for item, pinned in zip(inputs, command.inputs, strict=True)),
                 f"invocation inputs differ from plan: {command.label}")
        products = [entry["file"] for use in command.products
                    for name in use.names for entry in self._done["producers"][use.producer]["products"]
                    if entry["name"] == name]
        _require(record["products"] == products and len(products) == sum(len(use.names) for use in command.products),
                 f"invocation products differ from plan: {command.label}")
        _require([entry["path"] for entry in record["outputs"]] == list(map(str, command.outputs)),
                 f"invocation outputs differ from plan: {command.label}")
        mode = command.mode
        if command.label.startswith(f"{mode}-build-"):
            target = command.label.removeprefix(f"{mode}-build-")
            reviewed = self._review["builds"]["byMode"][mode][target]["dependencies"]
            binary_output, graph = record["outputs"]
            _require(graph["length"] <= LOG_LIMIT, "oversized compiler dependency report")
            verify_dependencies(dispatch._intact(graph, data=True), reviewed)
            path = command.outputs[0]
            _require(os.access(path, os.X_OK), "missing executable build output")
            mark, _ = read(path, expected=binary_output["sha256"], cap=256 * 1024 * 1024)
            self._built_marks[path] = mark
        elif command.tests:
            self._check_built_executable(Path(command.argv[0]), executable["file"]["sha256"])
        binary = self.directory.parent / mode / "desktop-image-replay"
        if command.argv[0] == str(binary):
            if self._preflights:
                self._check_built_executable(binary, executable["file"]["sha256"])
            _require(executable["operand"] == executable["file"]["path"] == str(binary)
                     and executable == self._binary_marks.setdefault(command.mode, executable),
                     f"wrong mode executable: {command.label}")
            raw = dispatch._intact(record["log"], private=True, data=True)
            if command.exit == 0:
                _require(raw == (command.lines[0] + "\n").encode(), f"wrong raw replay line: {command.label}")
            else:
                probe = probes.Probe("refused-request", b"", exit=1, row=2, field="requested")
                probes.verify(probe, Path(command.argv[-1]), b"", raw, {})

    def mutate(self, label):
        try:
            _require(label in self._mutation_starts, f"unknown mutation: {label}")
            self._expect("commands", self._mutation_starts[label])
            mutation = self._mutations[label]
            if self._preflights:
                read(mutation.source, expected=digest(self._fixture), private=True)
            super().mutate(label)
            with self._record("mutations", label):
                if self._preflights:
                    result = self._done["mutations"][label]
                    changed = self._fixture.replace(mutation.before, mutation.after, 1)
                    _require(result["source"]["sha256"] == digest(self._fixture)
                             and result["changed"]["sha256"] == digest(changed),
                             "mutation digests differ from the approved one-byte edit")
        except BaseException:
            self._failed = True
            raise

    def _check_journal(self, manifest):
        _require(not self._failed and len(self._entries) == len(self._order), "incomplete ordered dispatch")
        dispatch._directory(self._journal, (f"{i}.json" for i in range(len(self._order))))
        dispatch._directory(self.directory / "restore", self._producers)
        dispatch._directory(self.directory / "native", self._commands)
        records = {}
        for phase in ("producers", "commands", "mutations"):
            planned = [label for kind, label in self._order if kind == phase]
            _require(manifest["plan"][phase] == planned
                     and [record["label"] for record in manifest[phase]] == planned,
                     f"wrong manifest order: {phase}")
            records[phase] = dict(zip(planned, manifest[phase], strict=True))
        for i, ((phase, label), descriptor) in enumerate(zip(self._order, self._entries, strict=True)):
            record = records[phase][label] if phase in records else self._auxiliary[phase, label]
            if phase == "aliases":
                alias_capture.revalidate(record)
            elif phase == "comparison":
                dispatch._intact(record, private=True)
            elif phase == "version":
                for item in record["inputs"]:
                    dispatch._check_input(item)
                for item in (record["outcome"], *record["streams"]):
                    dispatch._intact(item, private=True)
            elif phase == "probes":
                for item in record:
                    for entry in (item["fixture"], item["outcome"], *item["streams"]):
                        dispatch._intact(entry, private=True)
            expected = {"ordinal": i, "phase": phase, "record": record}
            _require(dispatch._intact(descriptor, private=True, data=True) == dispatch._json(expected),
                     f"journal differs from manifest at {i}: {label}")

    def finish(self):
        _require(not self._failed and len(self._entries) == len(self._order), "incomplete ordered dispatch")
        planned = {phase: [label for kind, label in self._order if kind == phase] for phase in self._done}
        self._check_journal({"plan": planned, **{phase: list(done.values()) for phase, done in self._done.items()}})
        for mark in (*self._bound, *self._built_marks.values()):
            recheck(mark)
        manifest = super().finish()
        self._check_journal(dispatch._decode(dispatch._intact(manifest, private=True, data=True)))
        return manifest


def git(checkout, *args):
    return subprocess.run(("git", *args), cwd=checkout, stdin=subprocess.DEVNULL, capture_output=True,
                          env=GIT_ENV, timeout=30, check=True).stdout


def check_revision(checkout, revision):
    _require(checkout == ROOT and isinstance(revision, str) and re.fullmatch(r"[0-9a-f]{40}", revision),
             "expected this checkout and its full independently reviewed revision")
    _require(git(checkout, "rev-parse", "--show-toplevel").decode().rstrip("\n") == str(checkout)
             and git(checkout, "rev-parse", "HEAD").decode().rstrip("\n") == revision,
             "checked revision differs from reviewed revision")
    _require(not git(checkout, "status", "--porcelain", "--untracked-files=all"),
             "reviewed checkout must be clean")


def read_checkout(checkout, revision):
    marks = []
    fixture = None
    for path in BOUND_FILES:
        mark, raw = read(checkout / path, cap=LOG_LIMIT)
        _require(raw == git(checkout, "show", f"{revision}:{path}"), f"checked source drift: {path}")
        if path.endswith("/replay_test.odin"):
            fixture = probes.fixture(raw.decode("utf-8"))
        marks.append(mark)
    return tuple(marks), fixture


def historical(custody_directory, model_raw):
    marks = []
    files = {}
    for name, expected in PINS.items():
        mark, files[name] = read(custody_directory / name, expected=expected)
        marks.append(mark)
    try:
        rebuilt = reconstruct(model_raw, files)
        vector, frozen = read(VECTOR, expected=VECTOR_SHA)
        _require(rebuilt == frozen, "historical reconstruction differs from the frozen vector")
        source = decode(files["image3.json"])
        batch = decode(files["imrun2-inventory.json"])
        original = origin(source, batch, model_runs(model_raw))
    except (ValueError, KeyError, TypeError, RecursionError) as error:
        raise Rejected(f"historical join rejected: {error}") from error
    for stream, record in source["steps"].items():
        mark, _ = read(custody_directory / f"image3-{stream}.log", expected=record["sha256"],
                       empty=stream == "check", cap=LOG_LIMIT)
        marks.append(mark)
    for record in batch["executions"]:
        for extension, stream in (("out", "stdout"), ("err", "stderr")):
            mark, _ = read(custody_directory / f"{record['suite']}.{extension}",
                           expected=record[f"{stream}Sha256"], empty=stream == "stderr", cap=LOG_LIMIT)
            marks.append(mark)
    return marks, {
        "archiveOriginal": str(original),
        "vector": vector.evidence(),
        "historicalSource": source,
        "historicalBatch": batch,
        "provenanceGaps": [
            "Quint version and Rust evaluator identity were not recorded.",
            "The historical source commit is outside the reviewed ancestry. The pinned model bytes agree.",
            "The historical executable digest comes from the batch record. Its reproducible build is unavailable.",
        ],
    }


def path_value(value):
    _require(type(value) is str and "\0" not in value and "\n" not in value and str(Path(value)) == value,
             "expected a canonical recorded path")
    path = Path(value)
    canonical_operand(path)
    return path


def pins(values):
    _require(type(values) is dict, "expected a path-to-digest map")
    result = {}
    for value, sha in values.items():
        _require(type(sha) is str and HEX.fullmatch(sha), f"invalid independent digest: {value}")
        result[path_value(value)] = sha
    return result


def load_review(path, expected, checkout, revision, archive, mode):
    _require(type(expected) is str and HEX.fullmatch(expected), "missing independent diagnostic review digest")
    mark, raw = read(path, expected=expected, cap=LOG_LIMIT)
    body = decode(raw)
    _require(type(body) is dict and body.keys() ==
             {"version", "revision", "vectorSha256", "archive", "custody", "source", "refusal",
              "compiler", "toolFiles", "dependencies"}, "invalid review record fields")
    _require(type(body["version"]) is int and body["version"] == 1 and body["revision"] == revision
             and body["vectorSha256"] == VECTOR_SHA and path_value(body["archive"]) == archive,
             "review does not bind this revision, vector and archive")
    sources = body["source"]
    _require(type(sources) is dict and sources.keys() == SOURCE_SPELLINGS.keys()
             and all(type(value) is str and value in SOURCE_SPELLINGS[key] for key, value in sources.items()),
             "unreviewed historical ITF source spelling")
    refusals = body["refusal"]
    _require(type(refusals) is dict and refusals.keys() == REFUSALS
             and all(type(value) is str and value and not any(c in value for c in "\r\n\0")
                     for value in refusals.values()), "missing reviewed exact native refusal diagnostics")

    compiler = path_value(body["compiler"])
    tools = pins(body["toolFiles"])
    _require(compiler in tools and os.access(compiler, os.X_OK), "missing pinned executable compiler")
    dependencies = body["dependencies"]
    _require(type(dependencies) is dict and set(dependencies) == set(check_modes.select(("none", "speed"))),
             "review must cover each selected mode")
    reviewed = dependencies[mode]
    _require(type(reviewed) is dict and reviewed.keys() == {"source_files", "load_files"},
             "missing compiler dependency categories")
    closure = {key: pins(value) for key, value in reviewed.items()}
    sources_needed = {HERE / name for name in ("main.odin", "wire.odin", "compare.odin")}
    sources_needed.add(checkout / "odin/desktopimage/transition.odin")
    _require(sources_needed <= closure["source_files"].keys()
             and any(path.is_relative_to(checkout / "vendor/raven/quint-odin")
                     for path in closure["source_files"]), "incomplete reviewed Odin closure")

    configured = tomllib.loads((checkout / "mise.toml").read_text())["tools"]["odin"]
    _require(type(configured) is str and re.fullmatch(r"dev-[0-9]{4}-[0-9]{2}", configured),
             "unrecognized checkout compiler pin")
    return mark, body, compiler, configured, tools, closure


def _stage_authorization():
    # Opening this gate requires reviewed real tool/link capture and separate
    # coordinator authority. A valid index authenticates inputs only.
    raise Rejected("ordinary image stage has no authorized launch")


def _disjoint_roots(*roots):
    existing = set()
    for index, left in enumerate(roots):
        canonical_operand(left)
        for right in roots[:index]:
            _require(not (left.is_relative_to(right) or right.is_relative_to(left)),
                     f"overlapping owner roots: {left} and {right}")
        try:
            info = left.lstat()
        except FileNotFoundError:
            continue
        physical = info.st_dev, info.st_ino
        _require(physical not in existing, f"aliased owner root: {left}")
        existing.add(physical)


def _stage_checkout(revision):
    check_revision(ROOT, revision)
    gitlink = git(ROOT, "ls-tree", "-z", revision, "--", "vendor/raven")
    match = re.fullmatch(rb"160000 commit ([0-9a-f]{40})\tvendor/raven\0", gitlink)
    _require(match is not None, "missing reviewed Raven gitlink")
    tracked = git(ROOT, "ls-tree", "-rz", "--name-only", revision, "--",
                  schema.IMAGE_PACKAGE[1:], schema.REPLAY_PACKAGE[1:])
    paths = frozenset(ROOT / os.fsdecode(path) for path in tracked.split(b"\0") if path)
    return match[1].decode("ascii"), paths


def _stage_references(records):
    """Keep distinct evidence roles while permitting shared build inputs."""
    review = records["diagnostic"]
    rosters = records["rosters"]
    builds = schema.Pins()
    schema.diagnostic(review, tuple(review["dependencies"]), builds)
    schema.builds(records["builds"], tuple(review["dependencies"]), review, rosters["guardSource"], builds)
    for name in ("guardSource", "probeSource"):
        builds.add(rosters[name], f"rosters.{name}")

    class EvidencePins(schema.Pins):
        def __init__(self):
            super().__init__()
            self.roles = {}

        def add(self, value, at, *, stream=False):
            # A common executable may have been used by both reviewed samples.
            role = "transcript interpreter" if at.endswith(".launch.executable") else at
            path = value["path"]
            _require(path not in builds.by_path and self.roles.setdefault(path, role) == role,
                     f"overlapping named evidence: {path}")
            super().add(value, at, stream=stream)

    evidence = EvidencePins()
    schema.profile(records["profile"], review, evidence)
    evidence.add(rosters["probeFixture"], "rosters.probeFixture")
    schema.transcripts(records["transcripts"], evidence)
    schema.comparisons(records["comparisons"], evidence)
    return builds, evidence


def _stage_marks(index, records, roots, historical_root, bound):
    reviews = (index.index_mark, *index.record_marks.values())
    builds, evidence = _stage_references(records)
    paths = builds.by_path.keys() | evidence.by_path.keys()
    review_paths = {str(mark.path) for mark in reviews}
    sealed_paths = {str(mark.path) for mark in bound}
    _require(not sealed_paths.intersection(review_paths | evidence.by_path.keys()),
             "review or named evidence overlaps a sealed helper")
    historic_alias = Path(records["comparisons"]["historicalAlias"]["path"])
    for path in map(Path, review_paths | paths):
        _require(not any(path.is_relative_to(root) for root in roots),
                 f"input overlaps an owner root: {path}")
        _require(not path.is_relative_to(historical_root) or
                 path == historic_alias == historical_root / "imgalias3.json",
                 f"input overlaps historical custody: {path}")
    _require(not paths & review_paths, "named evidence overlaps a review file")

    executable_paths = {sample["launch"]["executable"]["path"]
                        for sample in records["transcripts"]["samples"].values()}
    marks = {}
    identities = {mark.identity[:2] for mark in reviews}
    for value, sha in sorted((builds.by_path | evidence.by_path).items()):
        path = Path(value)
        if value in executable_paths:
            mark = alias_capture._interpreter_mark(path, sha)
        elif value in builds.by_path:
            mark = link_capture.file_mark(path, expected=sha)
        else:
            length = evidence.lengths.get(value)
            cap = length if length is not None else LOG_LIMIT
            mark, _ = read(path, expected=sha, cap=cap, empty=length == 0)
            _require(length is None or mark.identity[6] == length, f"wrong reviewed stream length: {path}")
        _require(mark.identity[:2] not in identities, f"reused input identity: {path}")
        identities.add(mark.identity[:2])
        marks[path] = mark
    return marks


def _stage_samples(profile, plan, marks):
    for lane, record in profile["lanes"].items():
        schema.literal(record["generated"], {}, f"profile.{lane}.generated must be empty")
        held, current = (Path(record[key]["path"]) for key in ("heldSample", "currentSample"))
        entries = {entry.case.name: entry for entry in getattr(plan, lane)}
        _require(held.name == current.name and held.name in entries,
                 f"profile.{lane}: sample position differs from the vector")
        entry = entries[held.name]
        for path, expected in ((held, entry.file_sha256), (current, marks[current].sha256)):
            mark, raw = read(path, expected=expected)
            _require(mark == marks[path], f"sample identity changed: {path}")
            doc, rows = _rows(raw, entry.case.rows)
            schema.trace_metadata(record, doc["#meta"], run=held.name.removesuffix(".itf.json"),
                                  actual_sha256=mark.sha256, expected_sha256=expected)
            _require(digest(canonical(rows)) == entry.rows_sha256, f"sample rows differ from the vector: {path}")


def _drive_stage(owner, plan, alias_inputs):
    phases = {label for mutation in plan.mutations
              for label in (*mutation.baseline, *mutation.mutant, *mutation.restored)}
    actions = {"producers": owner.produce, "commands": owner.invoke, "version": owner.preflight,
               "comparison": owner.compare_mode, "probes": owner.probe_mode, "mutations": owner.mutate,
               "aliases": lambda _: owner.capture_aliases(**alias_inputs)}
    for phase, label in owner._order:
        if phase != "commands" or label not in phases:
            actions[phase](label)


def _stage_comparisons(owner, modes):
    auxiliary = owner._auxiliary
    aliases = auxiliary["aliases", "aliases"]
    alias_body = dispatch._decode(dispatch._intact(aliases, private=True, data=True))
    first = alias_body["comparison"]
    comparisons = {modes[0]: {key: first[key] for key in ("path", "length", "sha256")}}
    comparisons.update((mode, auxiliary["comparison", mode]) for mode in modes[1:])
    for descriptor in comparisons.values():
        body = dispatch._decode(dispatch._intact(descriptor, private=True, data=True))
        for pair in body["files"]:
            for name in ("held", "current"):
                item = pair[name]
                mark = Mark(Path(item["path"]), tuple(item["identity"]), item["sha256"])
                recheck(mark, private=True)
    return aliases, comparisons


def _publish_stage(run, expected_directory, evidence):
    path = run / "aggregate.json"
    raw = canonical(evidence) + b"\n"
    with directory(run) as fd:
        _require(identity(os.fstat(fd)) == expected_directory, "owner run directory changed before publication")
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        with os.fdopen(os.open(path.name, flags, 0o600, dir_fd=fd), "wb") as stream:
            written = os.fstat(stream.fileno())
            try:
                _require(stream.write(raw) == len(raw), f"short aggregate write: {path}")
                dispatch._sync(stream)
                stream.close()
                os.fsync(fd)
                mark, _ = read(path, expected=digest(raw), cap=len(raw), private=True)
                _require(mark.identity[:2] == (written.st_dev, written.st_ino), "aggregate file replaced")
            except BaseException:
                named = os.stat(path.name, dir_fd=fd, follow_symlinks=False)
                if os.path.samestat(written, named):
                    os.unlink(path.name, dir_fd=fd)
                    os.fsync(fd)
                raise
    return path


def stage(revision: str, archive: Path, run: Path, review: Input, mutations_root: Path) -> Path:
    """Stage the closed owner and publish its aggregate after custody exits."""
    try:
        return _stage(revision, archive, run, review, mutations_root)
    except (OSError, ValueError, TypeError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
        raise Rejected(f"{error}; owner evidence: {run}") from error


def _stage(revision, archive, run, review, mutations_root):
    _stage_authorization()
    _require(type(review) is Input, "expected an independently pinned owner index")
    roots = (archive, run, mutations_root)
    _disjoint_roots(*roots)
    _require(run.parent.is_relative_to(ROOT / ".raven")
             and not any(path.is_relative_to(ROOT) or ROOT.is_relative_to(path)
                         for path in (archive, mutations_root)),
             "expected a checkout .raven run and separate archive and mutation storage")
    raven, tracked = _stage_checkout(revision)
    modes = check_modes.select(("none", "speed"))
    dispatch._directory(run.parent)
    dispatch._directory(mutations_root, ())
    bound, fixture = read_checkout(ROOT, revision)
    plan = expected_inventory()

    with interruptible(), custody(archive):
        index = load_index(review, checkout=ROOT, revision=revision, raven=raven, modes=modes,
                           archive=archive, tracked_sources=tracked, excluded_roots=roots)
        records = index.records
        history_root = path_value(records["diagnostic"]["custody"])
        _disjoint_roots(*roots, history_root)
        marks = _stage_marks(index, records, roots, history_root, bound)
        _stage_samples(records["profile"], plan, marks)
        model = next(mark for mark in bound if mark.path == ROOT / MODEL)
        history, history_report = historical(history_root, read(model.path, expected=model.sha256)[1])
        history_marks = {mark.path: mark for mark in history}
        _require(all(mark == history_marks.get(mark.path, mark) for mark in marks.values()),
                 "historical evidence changed between reads")
        held = Archive(archive, plan)
        sources = records["diagnostic"]["source"]
        owner_commands = owner_plan(run, plan, modes, records, mutations_root)
        dispatch._mkdir(run)
        created = run.lstat()
        sync_directory(run.parent)
        snapshots = {}
        for mode in modes:
            prepare_mode(run, mode, mutations_root, fixture)
            dest = run / mode / "snapshots"
            snapshots[mode] = (dest, *held.copy(dest, run / mode / "staging", sources))

        for snapshot in snapshots.values():
            held.recheck(*snapshot)
        index.recheck()
        owner = OrderedDispatch(run, revision=revision, inputs=tuple(Input(mark.path, mark.sha256) for mark in bound),
                                plan=owner_commands, review=records, mutations_root=mutations_root)
        _drive_stage(owner, owner_commands, {
            "archive": held, "profile": Input(index.record_marks["profile"].path, index.record_marks["profile"].sha256),
            "raven": raven, "sources": sources, "historical_root": Path(history_report["archiveOriginal"]),
            "historical": _input_ref(records["comparisons"]["historicalAlias"]),
            "interpreter": _input_ref(records["transcripts"]["samples"]["directed"]["launch"]["executable"]),
            "script": Input(alias_capture.SCRIPT, next(mark.sha256 for mark in bound if mark.path == alias_capture.SCRIPT)),
        })
        completion = owner.finish()
        manifest = dispatch.revalidate(completion, checkout=ROOT, owner=owner.owner, revision=revision)
        owner._check_journal(manifest)
        aliases, comparisons = _stage_comparisons(owner, modes)
        for snapshot in snapshots.values():
            held.recheck(*snapshot)
        dispatch._directory(mutations_root, modes)
        for mode in modes:
            dispatch._directory(mutations_root / mode, ("fixture.itf.json",))
        for mark in (*bound, *history, *marks.values(), *owner._built_marks.values()):
            recheck(mark)
        index.recheck()
        check_revision(ROOT, revision)
        _require(modes == check_modes.select(("none", "speed")), "mode policy changed at closure")
        dispatch._directory(run, ("current", *modes))
        evidence = {
            "version": 1, "owner": owner.owner, "revision": revision, "raven": raven, "modes": modes,
            "vectorSha256": VECTOR_SHA, "accepted": False, "completion": completion,
            "review": {"index": index.index_mark.evidence(),
                       "records": {name: mark.evidence() for name, mark in index.record_marks.items()}},
            "inputs": [mark.evidence() for mark in marks.values()],
            "history": {"report": history_report, "inputs": [mark.evidence() for mark in history]},
            "archive": {"root": str(archive), "directories": held.directories,
                        "files": [mark.evidence() for mark in held.files.values()]},
            "snapshots": {mode: {"directories": directories, "files": [mark.evidence() for mark in copies.values()]}
                          for mode, (_, directories, copies) in snapshots.items()},
            "journal": owner._entries, "aliases": aliases, "comparisons": comparisons,
            "preflights": {mode: owner._auxiliary["version", mode] for mode in modes},
            "probes": {mode: owner._auxiliary["probes", mode] for mode in modes},
        }
        expected_directory = identity(run.lstat())
        _require(expected_directory[:2] == (created.st_dev, created.st_ino), "owner run directory identity changed")
    return _publish_stage(run, expected_directory, evidence)


def _input_ref(record):
    return Input(Path(record["path"]), record["sha256"])


def file_marks(paths):
    result = {}
    for path, expected in paths.items():
        before = identity(path.lstat())
        evidence = dispatch._describe(path, linked=True)
        _require(before == identity(path.lstat()) and evidence["sha256"] == expected,
                 f"build input differs from reviewed pin: {path}")
        result[path] = dict(evidence, identity=before)
    return result


def log_record(path):
    return dispatch._describe(path, private=True, empty=True)


def foreground_outcome(folder, record):
    descriptor = log_record(folder / "outcome.json")
    _require(dispatch._intact(descriptor, private=True, data=True) == dispatch._json(evidence_value(record)),
             f"foreground outcome differs from the completed child: {folder}")
    return descriptor


def foreground(command, folder, records):
    """Log separate complete streams and reap the group leader before returning."""
    dispatch._mkdir(folder)
    record = {"command": asdict(command), "state": "interrupted", "exit": None, "complete": False}
    records.append(record)
    stdout, stderr = folder / "stdout", folder / "stderr"
    try:
        with dispatch._open_new(stdout) as out, dispatch._open_new(stderr) as err:
            try:
                child = subprocess.Popen(command.argv, cwd=command.cwd, env=dict(command.env),
                                         stdin=subprocess.DEVNULL, stdout=out, stderr=err, process_group=0)
                try:
                    record["exit"] = child.wait(timeout=command.timeout)
                    record["state"] = "exited"
                except subprocess.TimeoutExpired:
                    record["state"] = "timeout"
                finally:
                    # Signal only while the child PID is still owned. After
                    # wait it can be recycled as an unrelated process group.
                    if child.returncode is None:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        finally:
                            record["exit"] = child.wait()
            finally:
                dispatch._sync(out)
                dispatch._sync(err)
        record.update(stdout=log_record(stdout), stderr=log_record(stderr), complete=True)
    except BaseException as error:
        record["failure"] = str(error) or type(error).__name__
        for path in (stdout, stderr):
            if path.exists():
                record[path.name] = log_record(path)
        raise
    finally:
        dispatch._write(folder / "outcome.json", dispatch._json(evidence_value(record)))
    _require(record["state"] == "exited" and type(record["exit"]) is int and record["exit"] == command.exit,
             f"unexpected child result ({record['state']}, {record['exit']}): {folder}")
    return record


def evidence_value(obj):
    if isinstance(obj, Path):
        return str(obj)
    if isinstance(obj, dict):
        return {key: evidence_value(value) for key, value in obj.items()}
    if isinstance(obj, (list, tuple)):
        return [evidence_value(value) for value in obj]
    return obj


def stream(record, name):
    entry = record[name]
    _require(entry["length"] <= LOG_LIMIT, f"unexpected oversized child output: {entry['path']}")
    return dispatch._intact(entry, private=True, data=True)


def verify_version(command, compiler_version, output):
    invoked = os.fsencode(command.argv[0])
    expected = (re.escape(invoked) + rb" version " + compiler_version.encode()
                + rb"(?:[: ][^\r\n\0]*|-nightly(?::[0-9a-f]{7,40})?)?\n")
    _require(invoked.startswith(b"/") and invoked.endswith(b"/odin")
             and re.fullmatch(expected, stream(output, "stdout")) and not stream(output, "stderr"),
             "compiler version differs from checkout pin")


def _build_argv(compiler, package, mode, executable, dependencies, flags=()):
    return (str(compiler), "build", str(package), f"-o:{mode}", "-vet", "-vet-nil-deref",
            "-vet-uninitialized", "-vet-atomic-access", *flags, f"-out:{executable}",
            "-export-dependencies:json", f"-export-dependencies-file:{dependencies}")


def verify_dependencies(raw, closure):
    actual = decode(raw)
    _require(type(actual) is dict and actual.keys() == closure.keys(), "unexpected Odin dependency categories")
    for key, names in actual.items():
        _require(type(names) is list, f"invalid compiled dependency list: {key}")
        paths = [path_value(value) for value in names]
        _require(len(paths) == len(set(paths)) and set(paths) == {Path(value) for value in closure[key]},
                 f"compiled dependency closure differs from review: {key}")


def collect(run: Path, revision: str, mode: str, target: str, compiler: Path,
            tools: tuple[Path, ...], mutations_root: Path, fixture: bytes) -> Path:
    raise Rejected("image link capture has no authorized launch")


def _collect(run, revision, mode, target, compiler, tools, mutations_root, fixture, *, foreground):
    """Exercise the diagnostic protocol with an explicitly supplied child runner."""
    with interruptible():
        return _collect_diagnostic(run, revision, mode, target, compiler, tools, mutations_root, fixture,
                                   foreground=foreground)


def _collect_diagnostic(run, revision, mode, target, compiler, tools, mutations_root, fixture, *, foreground):
    modes = check_modes.select(("none", "speed"))
    _require(mode in modes, f"unknown capture mode: {mode!r}")
    package, slot = _build_slot(run / mode, target, capture=True)
    flags = link_capture.capture_flags(slot)
    _disjoint_roots(run, mutations_root)
    _require(run.parent.is_relative_to(ROOT / ".raven"), "capture run must be under this checkout's .raven")
    _require(not mutations_root.is_relative_to(ROOT), "capture mutation storage overlaps checkout")
    for path in (compiler, *tools):
        link_capture.absolute_operand(path)
        _require(not path.is_relative_to(run) and not path.is_relative_to(mutations_root),
                 f"capture tool overlaps work storage: {path}")

    raven, _ = _stage_checkout(revision)
    dispatch._directory(run.parent)
    dispatch._directory(mutations_root)
    for output in (slot.binary, slot.graph, slot.dep):
        link_capture.require_absent(output, "capture output")
    link_capture.require_absent(slot.root, "capture slot")
    link_capture.require_absent(run, "capture run")
    link_capture.require_absent(mutations_root / mode, "capture mutation slot")
    tool_paths = (compiler, *(path for path in tools if path != compiler))

    command = build_command(compiler, package, mode, target, slot, (), flags)
    dispatch._mkdir(run)
    prepare_mode(run, mode, mutations_root, fixture)
    dispatch._mkdir(slot.root.parent)
    dispatch._mkdir(slot.root)
    dispatch._directory(slot.root, ())
    folder = run / mode / "logs" / "link-capture"
    dispatch._mkdir(folder)
    manifest = folder / "link-diagnostic.json"
    issues = []
    before = link_capture.slot_inventory(slot, issues)
    _require(not issues and not before["entries"], f"capture slot is not fresh: {slot.root}")
    mode_before = link_capture.mode_inventory(slot, issues, products=False)
    report = {"kind": "link-diagnostic", "accepted": False, "result": "failed", "mode": mode,
              "target": target, "issues": issues,
              "slotBefore": before, "modeBefore": mode_before, "exit": None, "logComplete": False}
    try:
        _require(not issues, f"unexpected capture mode inventory: {mode_before['path']}")
        for output in command.outputs:
            link_capture.require_absent(output, "capture output")
        # Observe every supplied tool before enforcing strict single-link admission.
        tool_ids = link_capture.tool_identities(tool_paths, issues)
        report["toolIdentitiesBefore"] = tool_ids
        marks = link_capture.observed_tools(tool_paths, tool_ids)
        _require(compiler.name == "odin" and marks[0].identity[2] & 0o111, "invalid capture compiler executable")
    except (OSError, ValueError, RuntimeError) as error:
        report["failure"] = str(error)
        dispatch._write(manifest, dispatch._json(evidence_value(report)))
        raise Rejected(f"{error}; evidence: {manifest}") from error

    request_path = folder / "request.json"
    written = dispatch._write(request_path, dispatch._json(evidence_value({
        "kind": "link-diagnostic", "accepted": False, "revision": revision, "raven": raven,
        "modes": modes, "mode": mode, "target": target, "command": asdict(command),
        "toolsObserved": [mark.evidence() for mark in marks],
        "toolIdentitiesBefore": tool_ids, "slotBefore": before, "modeBefore": mode_before,
        "absentOutputs": command.outputs,
    })))
    request = link_capture.file_mark(request_path, private=True)
    _require(request.sha256 == written["sha256"] and request.identity[6] == written["length"],
             "capture request changed before launch")
    report["request"] = request.evidence()
    failure = None
    returned = None
    try:
        returned = foreground(command, folder)
    except BaseException as error:
        failure = error
    finally:
        try:
            _capture_evidence(folder, slot, before, returned, report)
            after = link_capture.tool_identities(tool_paths, issues)
            report["toolIdentitiesAfter"] = after
            _require(link_capture.file_mark(request_path, private=True) == request,
                     "capture request changed during launch")
            _require(link_capture.observed_tools(tool_paths, after) == marks, "observed capture tools changed")
            check_revision(ROOT, revision)
        except BaseException as error:
            if failure is None:
                failure = error
            else:
                issues.append(str(error) or type(error).__name__)
        if failure is not None:
            report["failure"] = str(failure) or type(failure).__name__
        elif not issues:
            report["result"] = "complete"
        dispatch._write(manifest, dispatch._json(evidence_value(report)))
    if failure is not None or issues:
        reason = report.get("failure") or "; ".join(issues)
        raise Rejected(f"{reason}; evidence: {manifest}") from failure
    return manifest


def _capture_evidence(folder, slot, before, returned, report):
    issues = report["issues"]
    log = link_capture.inspected_file(folder / "child.log", issues, cap=LOG_LIMIT, empty=True, private=True)
    outcome = link_capture.inspected_file(folder / "outcome.json", issues, cap=LOG_LIMIT, private=True)
    report["log"] = log.evidence() if log else None
    report["outcomeFile"] = outcome.evidence() if outcome else None
    report["exit"] = None
    report["logComplete"] = False
    if outcome:
        try:
            raw = link_capture.marked_bytes(outcome, LOG_LIMIT, private=True)
            record = dispatch._decode(raw)
            report["outcome"] = record
            _require(type(record) is dict and record.keys() == {"state", "exit", "log"},
                     "invalid capture foreground outcome")
            code = record["exit"]
            report["exit"] = code if type(code) is int else None
            _require(log is not None and dispatch._json(record["log"]) == dispatch._json({
                "path": str(log.path), "length": log.identity[6], "sha256": log.sha256,
            }),
                     "capture log differs from foreground outcome")
            report["logComplete"] = True
            _require(record["state"] == "exited" and type(code) is int and code == 0,
                     f"unexpected capture child result ({record['state']}, {code})")
            _require(returned == record, "returned capture outcome differs from persisted outcome")
        except (OSError, ValueError, RuntimeError) as error:
            issues.append(str(error))

    report["slotAfter"] = link_capture.slot_inventory(slot, issues)
    if report["slotAfter"].get("identity", ())[:2] != before["identity"][:2]:
        issues.append("capture slot identity changed")
    mode_after = link_capture.mode_inventory(slot, issues, products=True)
    report["modeAfter"] = mode_after
    mode_before = report["modeBefore"]
    mode_directories = {entry["path"]: entry["identity"][:3] for entry in mode_before["entries"]
                        if entry["expected"]}
    mode_entries = {entry["path"]: entry["identity"] for entry in mode_after["entries"]
                    if entry["identity"] is not None}
    if (mode_after.get("identity", ())[:3] != mode_before["identity"][:3]
        or any(mode_entries.get(path, ())[:3] != expected for path, expected in mode_directories.items())):
        issues.append("capture mode directory identity changed")
    products = {}
    dep_entry = next((entry for entry in report["slotAfter"]["entries"] if entry["path"] == str(slot.dep)), None)
    for name, path, cap in (("binary", slot.binary, None), ("graph", slot.graph, LOG_LIMIT),
                            ("dependencyInfo", slot.dep, LOG_LIMIT)):
        mark = link_capture.inspected_file(path, issues, cap=cap)
        products[name] = mark.evidence() if mark else None
        if name != "dependencyInfo" and mark and mode_entries.get(str(path)) != mark.identity:
            issues.append(f"capture product changed after mode inventory: {path}")
        if name == "dependencyInfo" and mark and (
            dep_entry is None or any(dep_entry[key] != value for key, value in products[name].items())
        ):
            issues.append(f"dependency information changed after slot inventory: {path}")
        if name == "binary" and mark and not mark.identity[2] & 0o111:
            issues.append(f"capture binary has no executable bit: {path}")
        if name == "graph" and mark:
            try:
                exported = decode(link_capture.marked_bytes(mark, LOG_LIMIT))
                _require(type(exported) is dict and exported.keys() == {"source_files", "load_files"}
                         and all(type(paths) is list and all(type(path) is str for path in paths)
                                 and len(paths) == len(set(paths)) for paths in exported.values()),
                         "invalid capture compiler dependency export")
            except (OSError, ValueError, RuntimeError) as error:
                issues.append(str(error))
    report["products"] = products


def build(checkout, directory, mode, compiler, compiler_version, tools, closure, report):
    executable = directory / "desktop-image-replay"
    dependencies = directory / "dependencies.json"
    env = environment(directory)
    records = report["build"]
    report["toolProvenanceGap"] = (
        "The driver checks the supplied toolFiles pins. Completeness of the toolchain roster, "
        "including the system linker and SDK inputs selected by the build environment, "
        "requires independent review."
    )
    bindings = {**tools, **closure["source_files"], **closure["load_files"]}
    _require(all(bindings[path] == sha for group in (tools, *closure.values()) for path, sha in group.items()),
             "conflicting tool/source pins")
    before = file_marks(bindings)
    report["buildInputs"] = list(before.values())
    version = Command(f"{mode}-version", (str(compiler), "version"), checkout, env, (), 30, mode=mode)
    output = foreground(version, directory / "version", records)
    verify_version(version, compiler_version, output)

    command = Command(f"{mode}-build", _build_argv(compiler, HERE, mode, executable, dependencies),
                      checkout, env, (), 180, outputs=(executable, dependencies), mode=mode)
    foreground(command, directory / "build", records)
    graph, raw = read(dependencies, cap=LOG_LIMIT)
    verify_dependencies(raw, closure)
    _require(file_marks(bindings) == before, "build inputs drifted")
    binary, _ = read(executable, cap=256 * 1024 * 1024)
    _require(os.access(executable, os.X_OK), "missing executable replay binary")
    report.update(binary=binary.evidence(), compilerReport=graph.evidence())
    return binary, graph, bindings, before


def run_held(plan, archive, directory, binary, copies, mode, records):
    dest = directory / "snapshots"
    roster = tuple(command for label in HELD
                   for command in commands(binary.path, dest / label.removeprefix("held-"), label,
                                           tuple(entry.case for entry in getattr(plan, label.removeprefix("held-"))), mode))
    _require(len(roster) == len({command.label for command in roster}) == len(copies),
             "invalid combined dispatch roster")
    for command in roster:
        pinned, = command.inputs
        key = pinned.path.parent.name, pinned.path.name
        saved = copies[key]
        original = archive.files[key]
        _require((pinned.path, pinned.sha256) == (saved.path, saved.sha256), "unpinned snapshot command")
        recheck(original)
        recheck(saved, private=True)
        recheck(binary)
        outcome = foreground(command, directory / "logs" / command.label, records)
        outcome["input"] = saved.evidence()
        verify_positive(command, outcome, stream(outcome, "stdout"), stream(outcome, "stderr"))
        recheck(binary)
        recheck(saved, private=True)
        recheck(original)
    match_dispatch(roster, records)


def match_dispatch(roster, records):
    _require(tuple(record["command"] for record in records) == tuple(map(asdict, roster)),
             "actual positive dispatch differs from plan")


def verify_positive(command, outcome, stdout, stderr):
    _require(outcome["state"] == "exited" and outcome["complete"] is True
             and type(outcome["exit"]) is int and outcome["exit"] == 0
             and stdout == (command.lines[0] + "\n").encode() and stderr == b"",
             f"wrong exact positive result: {command.label}")


def run_probes(fixture, checkout, binary, mode, directory, diagnostics, records):
    target = directory / "probes"
    dispatch._mkdir(target)
    for probe in probes.probes(fixture):
        fixture_file = target / f"{probe.name}.itf.json"
        entry = dispatch._write(fixture_file, probe.raw)
        command = Command(f"{mode}-probe-{probe.name}", (str(binary.path), probe.count, str(fixture_file)),
                          checkout, environment(directory), (Input(fixture_file, digest(probe.raw)),),
                          180, mode=mode, exit=probe.exit)
        recheck(binary)
        outcome = foreground(command, directory / "logs" / command.label, records)
        probes.verify(probe, fixture_file, stream(outcome, "stdout"), stream(outcome, "stderr"), diagnostics)
        dispatch._intact(entry, private=True)
        recheck(binary)


def replay_only(checkout: Path, revision: str, archive: Path, directory: Path, mode: str) -> Path:
    return diagnostic(checkout, revision, archive, directory, mode,
                      Path(os.environ.get("NOKO_IMAGE_DIAGNOSTIC_REVIEW", "")),
                      os.environ.get("NOKO_IMAGE_DIAGNOSTIC_REVIEW_SHA256", ""))


def diagnostic(checkout, revision, archive, directory, mode, review, review_sha):
    _require(mode in check_modes.select(("none", "speed")) and directory.name == mode, "invalid diagnostic mode")
    canonical_operand(directory)
    managed = checkout / ".raven"
    _require(directory.is_relative_to(managed) and directory.parent != managed,
             "diagnostic requires a private run directory under checkout .raven")
    dispatch._directory(directory.parent)
    dispatch._mkdir(directory)
    manifest = directory / "manifest.json"
    report = {"kind": "replay-only", "accepted": False, "result": "failed", "mode": mode,
              "checkout": checkout, "revision": revision, "archive": archive,
              "build": [], "positive": [], "probes": []}
    try:
        check_revision(checkout, revision)
        _require(not directory.is_relative_to(archive) and not archive.is_relative_to(directory.parent),
                 "overlapping work and archive roots")
        review_mark, reviewed, compiler, version, tools, closure = load_review(
            review, review_sha, checkout, revision, archive, mode)
        report["independentReview"] = review_mark.evidence()
        bound, fixture = read_checkout(checkout, revision)
        report["checkoutInputs"] = [item.evidence() for item in bound]
        model = checkout / MODEL
        plan = inventory(model, Input(VECTOR, VECTOR_SHA))
        history, report["historical"] = historical(path_value(reviewed["custody"]), read(model)[1])
        report["custodyInputs"] = [item.evidence() for item in history]
        for sub in ("home", "tmp", "logs", "home/config", "home/data", "home/cache", "home/state"):
            dispatch._mkdir(directory / sub)
        with custody(archive):
            held = Archive(archive, plan)
            dest = directory / "snapshots"
            directories, copies = held.copy(dest, directory / "staging", reviewed["source"])
            report["artifacts"] = [
                {"stream": key[0], "name": key[1], "rows": entry.case.rows, "rowsSha256": entry.rows_sha256,
                 "original": held.files[key].evidence(), "snapshot": copies[key].evidence()}
                for logical in ("directed", "random")
                for entry in getattr(plan, logical) for key in [(logical, entry.case.name)]
            ]
            binary, graph, bindings, before = build(checkout, directory, mode, compiler, version, tools, closure, report)
            held.recheck(dest, directories, copies)
            run_held(plan, held, directory, binary, copies, mode, report["positive"])
            run_probes(fixture, checkout, binary, mode, directory, reviewed["refusal"], report["probes"])

            for record in (*report["build"], *report["positive"], *report["probes"]):
                _require(record["complete"], "incomplete child evidence")
                for name in ("stdout", "stderr"):
                    dispatch._intact(record[name], private=True)
            held.recheck(dest, directories, copies)
            for mark in (*bound, *history, binary, graph, review_mark):
                recheck(mark)
            _require(file_marks(bindings) == before, "build input changed during replay")
            check_revision(checkout, revision)
            report["counts"] = {
                logical: {"files": len(getattr(plan, logical)), "rows": sum(entry.case.rows for entry in getattr(plan, logical))}
                for logical in ("directed", "random")
            }
        report["totalRows"] = sum(lane["rows"] for lane in report["counts"].values())
        sync_directory(directory.parent)
        report["result"] = "complete"
    except BaseException as error:
        report["failure"] = str(error) or type(error).__name__
        raise Rejected(f"{error or type(error).__name__}; evidence: {manifest}") from error
    finally:
        dispatch._write(manifest, canonical(evidence_value(report)) + b"\n")
    return manifest


@contextmanager
def interruptible():
    def stop(signum, frame):
        raise InterruptedError(f"received signal {signum}")

    previous = signal.signal(signal.SIGTERM, stop)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, previous)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--replay-only", nargs=2, metavar=("ARCHIVE", "D"))
    parser.add_argument("--revision", help="full independently reviewed checkout revision")
    args = parser.parse_args()
    if args.replay_only is None or args.revision is None:
        parser.error("the ordinary image owner is open; --replay-only ARCHIVE D and --revision are required")
    modes = check_modes.select(("none", "speed"))
    archive, run = map(path_value, args.replay_only)
    _require(run.parent.is_relative_to(ROOT / ".raven") and not run.is_relative_to(archive)
             and not archive.is_relative_to(run), "D must be fresh private scratch under this checkout's .raven")
    dispatch._directory(run.parent)
    dispatch._mkdir(run)
    sync_directory(run.parent)
    with interruptible():
        for mode in modes:
            print(replay_only(ROOT, args.revision, archive, run / mode, mode), flush=True)


if __name__ == "__main__":
    try:
        main()
    except (Rejected, OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        raise SystemExit(2) from None
