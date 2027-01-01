"""Synthetic Taskproof route controls. No child is launched."""

from dataclasses import replace
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from taskproof import check, controls, inventory

dispatch = check.dispatch
REVISION = "a" * 40
EMITTER_LOG = (
    b"Test #0 workhost.taskproof_emit_interrupt changed state to Successful.\n"
    b"Finished 1 test in 1ms. The test was successful.\n"
)


def wire(value):
    return (json.dumps(value, separators=(",", ":")) + "\n").encode()


def zeros(schema):
    values = {"S": "", "B": False, "N": 0, "U": 0, "I": 0, "[]I": []}
    return {name: zeros(kind) if isinstance(kind, tuple) else values[kind]
            for kind, names in schema for name in names.split()}


class TaskRouteTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.checkout = self.directory(self.base / "checkout")
        self.out = self.directory(self.base / "output")
        self.emit_scratch = self.scratch("emit-scratch")
        self.replay_scratch = self.scratch("replay-scratch")
        sqlite = self.checkout / check.SQLITE
        sqlite.parent.mkdir(parents=True)
        self.sqlite = self.write(sqlite, b"fake linked archive")
        self.replay = self.build("replay")
        self.emitter = self.build("emitter")
        self.route = check.Route(self.checkout, self.out, REVISION, "none", self.sqlite, self.replay)
        environment = patch.dict(check.os.environ, {"ODIN_CHECK_RELEASE": "", check.JOIN_ENV: "/stale"})
        environment.start()
        self.addCleanup(environment.stop)

    def directory(self, path):
        path.mkdir(mode=0o700)
        path.chmod(0o700)
        return path

    def scratch(self, name):
        directory = self.directory(self.base / name)
        self.directory(directory / "home")
        return directory

    def write(self, path, data, mode=0o600):
        path.write_bytes(data)
        path.chmod(mode)
        return dispatch.Input(path, hashlib.sha256(data).hexdigest())

    def build(self, role, *, tree=None, mode="none", variant="clean"):
        artifacts = self.directory(self.out / f"{mode}-{role}-{variant}")
        return check.Build(
            role, REVISION, mode, tree or self.checkout,
            self.write(artifacts / role, role.encode(), 0o700),
            self.write(artifacts / "build.log", b"synthetic completed build log\n"),
            (self.sqlite,), 0, variant,
        )

    def itf(self, model, count):
        variables = inventory.VARIABLES[model]
        return {
            "#meta": {"format": "ITF", "format-description": "https://apalache-mc.org/docs/adr/015adr-trace.html",
                      "source": f"tests/taskproof/{model}.qnt", "status": "ok",
                      "description": "Created by Quint on synthetic fixture", "timestamp": 1},
            "vars": list(variables),
            "states": [{**dict.fromkeys(variables, {}), "#meta": {"index": i},
                        "input": {"op": "init" if i == 0 else "late"}} for i in range(count)],
        }

    def lane(self, model, stream):
        root = self.out / model
        if not root.exists():
            self.directory(root)
        directory = self.directory(root / stream)
        cases = inventory.DIRECTED[model] if stream == "directed" else inventory.RANDOM
        products = tuple(self.write(directory / name, wire(self.itf(model, count))) for name, count in cases)
        return check.Lane(check.producer(model, stream), REVISION, directory, products)

    def pair(self, lane, name="late_run-8.itf.json", *, label="join", **options):
        return check.InterruptPair(
            options.pop("route", self.route), options.pop("emitter", self.emitter), self.out / label,
            check.Selection((lane,), name), self.emit_scratch, self.replay_scratch, **options,
        )

    def fake_emitter(self, command, *, transform=lambda rows: rows, log=EMITTER_LOG, status=0):
        directory = Path(dict(command.env)[check.JOIN_ENV])
        raw = (directory / "request.json").read_bytes()
        request = json.loads(raw)
        request_sha = hashlib.sha256(raw).hexdigest()
        path = Path(request["argv"][2])
        data = path.read_bytes()
        rows = []
        for index, state in enumerate(json.loads(data)["states"]):
            row = zeros(check.HOST_ROW)
            row.update(index=index, op=state["input"]["op"])
            rows.append(row)
        host = wire({"requestSha256": request_sha, "stream": "one", "index": 0,
                     "path": str(path), "itfSha256": hashlib.sha256(data).hexdigest(),
                     "rows": transform(rows)})
        self.write(directory / "host.jsonl", host)
        self.write(directory / "complete.json", wire({
            "requestSha256": request_sha, "hostSha256": hashlib.sha256(host).hexdigest(),
            "traces": 1, "rows": len(rows),
        }))
        return check.Result(command, status, "exited", True,
                            self.write(self.out / (directory.name + ".emit.log"), log))

    def fake_replay(self, command, *, status=0, stdout=None, stderr=b"", consumed=True):
        directory = Path(dict(command.env)[check.JOIN_ENV])
        request = (directory / "request.json").read_bytes()
        if consumed:
            self.write(directory / "consumed", hashlib.sha256(request).hexdigest().encode())
        if stdout is None:
            stdout = ("\n".join(command.lines) + "\n").encode()
        return check.Result(command, status, "exited", True,
                            self.write(self.out / (directory.name + ".stdout"), stdout),
                            self.write(self.out / (directory.name + ".stderr"), stderr))

    def test_literal_counts_bounds_and_recipe(self):
        totals = {"History": (33, 185), "Interrupt": (55, 403), "Authority": (33, 367)}
        for model, (size, rows) in totals.items():
            with self.subTest(model=model):
                cases = inventory.DIRECTED[model]
                self.assertEqual((len(cases), sum(n for _, n in cases)), (size, rows))
                self.assertEqual(len({name for name, _ in cases}), size)
                _, source, products = dispatch._trace_plan(check.producer(model, "directed"))
                self.assertEqual(source, f"tests/taskproof/{model}.qnt")
                self.assertEqual(tuple((name, low) for name, _, low, _ in products), cases)
        self.assertEqual(inventory.RANDOM, tuple((f"run-{i}.itf.json", 61) for i in range(1000)))
        self.assertEqual(inventory.DIRECTED["Interrupt"][8], ("late_run-8.itf.json", 18))
        self.assertEqual(inventory.DIRECTED["Interrupt"][13], ("idle_fail_true_run-13.itf.json", 7))
        self.assertEqual(inventory.DIRECTED["Authority"][19], ("lost_ack_run-19.itf.json", 10))

    def test_corpus_refuses_interrupt_and_wrong_sqlite(self):
        with self.assertRaisesRegex(dispatch.Rejected, "requires a pair"):
            check.corpus(self.route, "Interrupt", None, None, self.replay_scratch)
        retired = self.checkout / "vendor/hako/.raven/libhako_sqlite.a"
        retired.parent.mkdir()
        self.sqlite.path.rename(retired)
        with self.assertRaisesRegex(dispatch.Rejected, str(check.SQLITE)):
            check.corpus(self.route, "History", None, None, self.replay_scratch)
        self.sqlite.path.symlink_to(retired)
        with self.assertRaisesRegex(dispatch.Rejected, str(check.SQLITE)):
            check.corpus(self.route, "History", None, None, self.replay_scratch)

    def test_linked_archive_change_refused_even_with_retired_archive(self):
        lane = self.lane("Interrupt", "directed")
        pair = self.pair(lane)
        retired = self.checkout / "vendor/hako/.raven/libhako_sqlite.a"
        retired.parent.mkdir()
        self.write(retired, b"fake linked archive")
        self.write(self.sqlite.path, b"changed linked archive")
        with self.assertRaisesRegex(dispatch.Rejected, str(check.SQLITE)):
            pair.interrupt_emit()

    def test_corpus_complete_plan_bytewise_order_and_wrong_inputs(self):
        directed = self.lane("History", "directed")
        random = self.lane("History", "random")
        command = check.corpus(self.route, "History", directed, random, self.replay_scratch)
        self.assertEqual(command.argv, (str(self.replay.binary.path), "traces", "History",
                                        str(directed.root), str(random.root)))
        self.assertEqual(command.lines, (
            "taskproof History directed expected_seed=12345 traces=33 rows=185",
            "taskproof History random expected_seed=12345 traces=1000 rows=61000",
        ))
        self.assertNotIn(check.JOIN_ENV, dict(command.env))
        _, products, _ = check._selection(self.route, "History", check.Selection((directed, random)))
        self.assertEqual([item.file.path.name for item in products[33:37]],
                         ["run-0.itf.json", "run-1.itf.json", "run-10.itf.json", "run-100.itf.json"])
        for wrong in (replace(random, revision="b" * 40), replace(random, products=random.products[::-1]),
                      replace(random, recipe=replace(random.recipe, argv=(*random.recipe.argv, "extra")))):
            with self.subTest(wrong=wrong.recipe.label):
                with self.assertRaises(dispatch.Rejected):
                    check.corpus(self.route, "History", directed, wrong, self.replay_scratch)
        last = products[-1].file
        changed = self.write(last.path, wire(self.itf("History", 60)))
        pins = tuple(changed if pin == last else pin for pin in random.products)
        with self.assertRaisesRegex(dispatch.Rejected, "wrong row count"):
            check.corpus(self.route, "History", directed, replace(random, products=pins), self.replay_scratch)

    def test_emit_then_replay_exact_commands_and_single_use(self):
        lane = self.lane("Interrupt", "directed")
        pair = self.pair(lane)
        with self.assertRaisesRegex(dispatch.Rejected, "requires one completed emitter"):
            pair.interrupt_replay(None)
        emit = pair.interrupt_emit()
        directory = self.out / "join"
        self.assertEqual(emit.argv, (str(self.emitter.binary.path), "-tests:workhost.taskproof_emit_interrupt"))
        self.assertEqual(emit.products, ())
        self.assertEqual(emit.outputs, (directory / "host.jsonl", directory / "complete.json"))
        self.assertEqual(dict(emit.env)[check.JOIN_ENV], str(directory))
        self.assertEqual(dict(emit.env)["HOME"], str(self.emit_scratch / "home"))
        with self.assertRaises(dispatch.Rejected):
            pair.interrupt_emit()
        replay = pair.interrupt_replay(self.fake_emitter(emit))
        self.assertEqual(replay.argv, (str(self.replay.binary.path), "one", "Interrupt",
                                       str(lane.products[8].path)))
        self.assertEqual(replay.products, (dispatch.Use("Interrupt-directed", ("late_run-8.itf.json",)),))
        self.assertEqual(replay.outputs, (directory / "consumed",))
        self.assertEqual(dict(replay.env)["HOME"], str(self.replay_scratch / "home"))
        result = self.fake_replay(replay)
        self.assertEqual(pair.finish(result)[-1].path, directory / "consumed")
        with self.assertRaises(dispatch.Rejected):
            pair.finish(result)
        with self.assertRaisesRegex(dispatch.Rejected, "stale"):
            self.pair(lane)

    def test_full_interrupt_preflight_binds_both_lanes_before_emission(self):
        directed = self.lane("Interrupt", "directed")
        random = self.lane("Interrupt", "random")
        selection = check.Selection((directed, random))
        args = (self.route, self.emitter, self.out / "corpus-join", selection,
                self.emit_scratch, self.replay_scratch)
        product = random.products[999]
        incorrect = self.write(product.path, wire(self.itf("Interrupt", 60)))
        bad_random = replace(random, products=(*random.products[:-1], incorrect))
        with self.assertRaisesRegex(dispatch.Rejected, "wrong row count"):
            check.InterruptPair(*args[:3], check.Selection((directed, bad_random)), *args[4:])
        self.assertFalse((self.out / "corpus-join").exists())
        self.write(product.path, wire(self.itf("Interrupt", 61)))
        pair = check.InterruptPair(*args)
        emit = pair.interrupt_emit()
        request = json.loads((Path(dict(emit.env)[check.JOIN_ENV]) / "request.json").read_bytes())
        self.assertEqual(request["argv"], ["traces", "Interrupt", str(directed.root), str(random.root)])
        self.assertEqual(emit.products, ())

    def test_scalar_is_separate_from_corpus_and_requires_its_tracked_digest(self):
        name, _, _ = inventory.SCALAR
        source = Path(__file__).resolve().parent / "replay/history" / name
        target = self.checkout / "tests/taskproof/replay/history" / name
        target.parent.mkdir(parents=True)
        self.write(target, source.read_bytes())
        command = check.scalar(self.route, self.replay_scratch)
        self.assertEqual(command.argv[1:], ("one", "History", str(target)))
        self.assertEqual(command.products, ())
        self.assertEqual(command.lines, (f'taskproof History one path="{target}" rows=2',))
        self.write(target, wire(self.itf("History", 2)))
        with self.assertRaisesRegex(dispatch.Rejected, "observed input changed"):
            check.scalar(self.route, self.replay_scratch)

    def test_d3_emitter_products_refused_by_shared_dispatch(self):
        lane = self.lane("Interrupt", "directed")
        emit = self.pair(lane).interrupt_emit()
        directory = self.out / "dispatch"
        recipes = (check.producer("Interrupt", "directed"), check.producer("Interrupt", "random"))
        roots = tuple(directory / "products" / recipe.destination for recipe in recipes)
        uses = tuple(dispatch.Use(recipe.label, root=root) for recipe, root in zip(recipes, roots))
        consumer = dispatch.Command(
            "synthetic-corpus", (emit.argv[0], "traces", "Interrupt", *map(str, roots)),
            self.checkout, (), (), 1, products=uses, select="complete", lines=("complete",),
        )

        def plan(path, command, corpus_command):
            return dispatch.Dispatch(path, checkout=self.checkout, owner="synthetic",
                                     revision=REVISION, inputs=(self.sqlite,), producers=recipes,
                                     commands=(command, corpus_command))

        bad = replace(emit, products=(dispatch.Use("Interrupt-directed", ("late_run-8.itf.json",)),))
        with self.assertRaisesRegex(dispatch.Rejected, "wrong product operands"):
            plan(directory, bad, consumer)
        plan(directory, emit, consumer)

    def test_d3_mutant_has_no_output_operand_and_marker_checked_separately(self):
        lane = self.lane("Interrupt", "directed")
        diff = self.write(self.out / "reviewed.diff", b"synthetic reviewed diff")
        tree = self.directory(self.out / "mutant-tree")
        emitter = self.build("emitter", tree=tree, variant=diff.sha256)
        replay_build = self.build("replay", tree=tree, variant=diff.sha256)
        reviewed = check.ReviewedDiff("accept-late-output", diff)
        route = replace(self.route, replay=replay_build, mutation_diff=reviewed)
        witness = next(item.witness for item in controls.MUTATIONS if item.name == "accept-late-output")
        diagnostic = witness.diagnostic(lane.products[8].path).encode()
        for case in ("missing-marker", "extra-context", "open", "exact"):
            with self.subTest(case=case):
                pair = self.pair(lane, label=case, route=route, emitter=emitter)
                replay = pair.interrupt_replay(self.fake_emitter(pair.interrupt_emit()))
                self.assertEqual((replay.exit, replay.outputs), (1, ()))
                dispatch._command(replay, {"modes": ("none",)})
                with self.assertRaisesRegex(dispatch.Rejected, "no complete verdict"):
                    dispatch._command(replace(replay, outputs=(self.out / case / "consumed",)),
                                      {"modes": ("none",)})
                result = self.fake_replay(
                    replay, status=3 if case == "open" else 1, stdout=b"",
                    stderr=diagnostic + (b"extra context\n" if case == "extra-context" else b""),
                    consumed=case != "missing-marker",
                )
                if case == "exact":
                    self.assertEqual(pair.finish(result)[-1].path.name, "consumed")
                else:
                    with self.assertRaises((dispatch.Rejected, OSError)):
                        pair.finish(result)

    def test_escalation_mutant_requires_its_named_witness_and_exact_difference(self):
        lane = self.lane("Interrupt", "directed")
        diff = self.write(self.out / "reviewed.diff", b"synthetic escalation diff")
        tree = self.directory(self.out / "mutant-tree")
        emitter = self.build("emitter", tree=tree, variant=diff.sha256)
        replay_build = self.build("replay", tree=tree, variant=diff.sha256)
        route = replace(self.route, replay=replay_build,
                        mutation_diff=check.ReviewedDiff("escalation-selects-idle-action", diff))
        with self.assertRaisesRegex(dispatch.Rejected, "unreviewed Interrupt mutant witness"):
            self.pair(lane, route=route, emitter=emitter)
        pair = self.pair(lane, "idle_fail_true_run-13.itf.json", route=route, emitter=emitter)
        replay = pair.interrupt_replay(self.fake_emitter(pair.interrupt_emit()))
        witness = lane.products[13].path
        expected = f"{witness} row=6 field=state.outcome.state expected=failed actual=needsDecision\n"
        self.assertEqual(replay.lines, (expected.rstrip("\n"),))
        self.assertEqual(pair.finish(self.fake_replay(replay, status=1, stdout=b"",
                                                      stderr=expected.encode()))[-1].path.name, "consumed")

    def test_status_three_is_failure_for_clean_replay(self):
        lane = self.lane("Interrupt", "directed")
        pair = self.pair(lane)
        replay = pair.interrupt_replay(self.fake_emitter(pair.interrupt_emit()))
        receipt = self.fake_replay(replay, status=3, stdout=b"", stderr=b"open observation\n")
        with self.assertRaisesRegex(dispatch.Rejected, "expected exit 0, got 3"):
            pair.finish(receipt)
        with self.assertRaises(dispatch.Rejected):
            pair.finish(replace(receipt, exit=0))

    def test_refuses_incomplete_or_wrong_emitter(self):
        lane = self.lane("Interrupt", "directed")
        for label, log, status, state in (
            ("partial", EMITTER_LOG.rstrip(), 0, "exited"),
            ("wrong-test", EMITTER_LOG.replace(b"taskproof_emit_interrupt", b"other"), 0, "exited"),
            ("failed-emitter", EMITTER_LOG, 1, "exited"),
            ("timed-out", EMITTER_LOG, 0, "timeout"),
        ):
            with self.subTest(label=label):
                pair = self.pair(lane, label=label)
                result = self.fake_emitter(pair.interrupt_emit(), log=log, status=status)
                with self.assertRaises(dispatch.Rejected):
                    pair.interrupt_replay(replace(result, state=state))

    def test_refuses_join_substitution_and_malformed_suffix(self):
        lane = self.lane("Interrupt", "directed")
        for label in ("cross-pair", "request", "same-bytes-request", "complete",
                      "extra-file", "bad-row", "bad-width", "extra-key"):
            with self.subTest(label=label):
                pair = self.pair(lane, label=label)
                emit = pair.interrupt_emit()
                directory = self.out / label

                def rows_with_defect(rows):
                    if label == "bad-row":
                        rows[-1]["op"] = "init"
                    if label == "bad-width":
                        rows[-1]["guard"]["ordinal"] = 2**64
                    if label == "extra-key":
                        rows[-1]["call"]["unexpected"] = True
                    return rows

                result = self.fake_emitter(emit, transform=rows_with_defect)
                if label == "cross-pair":
                    other = self.pair(lane, label="other")
                    result = replace(result, command=other.interrupt_emit())
                if label == "request":
                    path = directory / "request.json"
                    self.write(path, path.read_bytes().replace(b'"version":1', b'"version":2'))
                if label == "same-bytes-request":
                    path = directory / "request.json"
                    replacement = self.write(self.out / "replacement", path.read_bytes())
                    replacement.path.replace(path)
                if label == "complete":
                    path = directory / "complete.json"
                    self.write(path, path.read_bytes().replace(b'"rows":18', b'"rows":17'))
                if label == "extra-file":
                    self.write(directory / ".hidden", b"")
                with self.assertRaises(dispatch.Rejected):
                    pair.interrupt_replay(result)

    def test_refuses_product_alias_missing_product_and_unpinned_archive(self):
        lane = self.lane("Interrupt", "directed")
        path = lane.products[-1].path
        alternate = self.out / path.name
        path.rename(alternate)
        with self.assertRaisesRegex(dispatch.Rejected, "unexpected inventory"):
            self.pair(lane)
        path.symlink_to(alternate)
        with self.assertRaisesRegex(dispatch.Rejected, "observed input"):
            self.pair(lane, name=path.name)
        with self.assertRaisesRegex(dispatch.Rejected, "SQLite"):
            self.pair(lane, route=replace(self.route, replay=replace(self.replay, closure=())))

    def test_release_mode_and_binary_replacement(self):
        lane = self.lane("Interrupt", "directed")
        emitter = self.build("emitter", mode="speed")
        replay_build = self.build("replay", mode="speed")
        route = replace(self.route, mode="speed", replay=replay_build)
        with self.assertRaisesRegex(dispatch.Rejected, "unselected"):
            self.pair(lane, route=route, emitter=emitter)
        with patch.dict(check.os.environ, {"ODIN_CHECK_RELEASE": "1"}):
            pair = self.pair(lane, route=route, emitter=emitter)
            command = pair.interrupt_emit()
            self.assertEqual(command.mode, "speed")
            result = self.fake_emitter(command)
            self.write(replay_build.binary.path, b"substituted replay", 0o700)
            with self.assertRaisesRegex(dispatch.Rejected, "observed input changed"):
                pair.interrupt_replay(result)

    def test_changed_host_record_after_replay_is_refused(self):
        lane = self.lane("Interrupt", "directed")
        pair = self.pair(lane)
        replay = pair.interrupt_replay(self.fake_emitter(pair.interrupt_emit()))
        result = self.fake_replay(replay)
        directory = self.out / "join"
        path = directory / "host.jsonl"
        changed = path.read_bytes().replace(b'"createdWall":0', b'"createdWall":1', 1)
        self.write(path, changed)
        path = directory / "complete.json"
        complete = json.loads(path.read_bytes())
        complete["hostSha256"] = hashlib.sha256(changed).hexdigest()
        self.write(path, wire(complete))
        with self.assertRaisesRegex(dispatch.Rejected, "changed after emission"):
            pair.finish(result)
