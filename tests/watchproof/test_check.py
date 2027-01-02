"""Synthetic Watch plan and refusal tests. All children are mocked."""

from dataclasses import replace
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from watchproof import check
import check_modes
from watchproof import inventory as ledger

dispatch = check.dispatch
ROOT = Path(__file__).resolve().parents[2]
SPEED, = check_modes.given(("speed",))


def private_file(path, raw):
    path.write_bytes(raw)
    path.chmod(0o600)
    return path


def seed_trace(path, *, stem="delivery", rows=25, ops=()):
    states = [{"#meta": {"index": index},
               "inp": {"op": ops[index] if index < len(ops) else "Stutter"}, "s": {}}
              for index in range(rows)]
    data = {"#meta": {"format": "ITF", "status": "ok", "source": f"tests/watchproof/{stem}.qnt"},
            "vars": ["inp", "s"], "states": states}
    return private_file(path, json.dumps(data).encode())


class WatchPlanTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.fixture = self.root / "fixture"
        self.fixture.mkdir(mode=0o700)
        for name in ("home", "tmp", "tmp/scratch", "public"):
            (self.fixture / name).mkdir(mode=0o700)
        self.route = check.Route(ROOT, self.root / "route", self.fixture,
                                 Path(sys.executable).resolve(), self.root / "public-bin",
                                 self.root / "runhost-bin", "none", ("0.itf.json",))
        self.plan = check.make_plan(self.route)

    def change_command(self, label, **fields):
        return replace(self.plan, commands=tuple(replace(command, **fields) if command.label == label else command
                                                 for command in self.plan.commands))

    def test_literal_producers_match_source_declarations_and_pinned_bounds(self):
        for stem, cases, directed, refutes in (("delivery", ledger.DELIVERY, 104, 6),
                                               ("refill", ledger.REFILL, 57, 4)):
            source = (ROOT / f"tests/watchproof/{stem}.qnt").read_text()
            self.assertEqual(tuple(name for name, _ in cases),
                             tuple(re.findall(r"(?m)^  run (\w+_run)\s*=", source)))
            self.assertIn('import prefix.* from "./prefix"', source)
            named = next(p for p in self.plan.producers if p.label == f"{stem}-named")
            seeded = next(p for p in self.plan.producers if p.label == f"{stem}-sim")
            self.assertEqual(len(check._lane_names(named)), directed)
            self.assertEqual(check._lane_names(seeded), tuple(f"{n}.itf.json" for n in range(80)))
            self.assertEqual(seeded.traces.cases, ((None, 25),) * 80)
            self.assertEqual(seeded.argv[4:-2], ("rust", "--invariant", "safe", "--max-samples",
                                               "80", "--n-traces", "80", "--max-steps", "24",
                                               "--seed", "12345"))
            self.assertEqual(sum(p.label.startswith(f"{stem}-never") for p in self.plan.producers), refutes)
        self.assertEqual(ledger.DELIVERY[65], ("Clock_claim_after_run", 18))
        self.assertEqual(ledger.REFILL[31], ("Pair_aggregate_overflow_run", 16))
        self.assertEqual(ledger.REFILL[-2:], (("Refill_static_maximum_drain_run", 40),
                                             ("Refill_window_maximum_drain_run", 1024)))

    def test_public_private_and_take_have_independent_exact_coverage(self):
        commands = self.plan.commands
        public = tuple(c for c in commands if c.label.startswith("public-"))
        delivery = tuple(c for c in commands if c.tests == (check.DELIVERY_TEST,))
        refill = tuple(c for c in commands if c.tests == (check.REFILL_TEST,))
        take = tuple(c for c in commands if c.tests == (check.TAKE_TEST,))
        self.assertEqual((len(public), len(delivery), len(refill), len(take)), (184, 184, 137, 20))
        self.assertEqual(tuple(c.products for c in public), tuple(c.products for c in delivery))
        for observer, witness in zip(public, delivery, strict=True):
            self.assertEqual(observer.argv[-2], dict(witness.env)["NOKO_WATCHPROOF_DELIVERY_ITF"])
            self.assertEqual(observer.lines, (check.PUBLIC_LINE,))
            self.assertEqual(observer.timeout, 180)
        self.assertEqual(tuple(c.products[0].names[0] for c in take)[-1], "0.itf.json")
        self.assertTrue(any(c.label == "take-delivery-named-Clock_claim_equal_run" for c in take))
        self.assertFalse(any(c.label == "take-delivery-named-Clock_timeout_revokes_first_run" for c in take))
        self.assertTrue(all("NOKO_WATCHPROOF_DELIVERY_TAKE_ITF" in dict(c.env) for c in take))
        self.assertTrue(all("NOKO_WATCHPROOF_REFILL_ITF" in dict(c.env) for c in refill))
        check.validate_plan(self.route, self.plan)
        # Test the shared Dispatch contract without producing or invoking anything.
        dispatch.Dispatch(self.route.directory, checkout=ROOT, owner="watchproof", revision="synthetic",
                          inputs=(ROOT / "tests/watchproof/inventory.py",), producers=self.plan.producers,
                          commands=commands)

    def test_removing_either_delivery_call_or_d2_verdict_is_refused(self):
        for prefix in ("public", "private", "take"):
            label = f"{prefix}-delivery-named-Clock_claim_equal_run"
            with self.subTest(label=label), self.assertRaisesRegex(dispatch.Rejected, label):
                check.validate_plan(self.route, replace(self.plan, commands=tuple(
                    c for c in self.plan.commands if c.label != label)))
        candidate = self.change_command("public-delivery-named-Epoch_run", lines=(), select="")
        with self.assertRaisesRegex(dispatch.Rejected, "public-delivery-named-Epoch_run"):
            check.validate_plan(self.route, candidate)

    def test_swapped_trace_or_witness_selector_is_refused(self):
        public = next(c for c in self.plan.commands if c.label == "public-delivery-sim-0")
        private = next(c for c in self.plan.commands if c.label == "private-delivery-sim-0")
        for candidate in (
            self.change_command(public.label, argv=(*public.argv[:-2],
                                                   public.argv[-2].replace("delivery-sim", "refill-sim"),
                                                   public.argv[-1])),
            self.change_command(private.label, env=(*private.env[:-1],
                                                   (private.env[-1][0], private.env[-1][1].replace("0.itf", "1.itf")))),
            self.change_command(private.label, argv=(private.argv[0], f"-tests:{check.TAKE_TEST}")),
        ):
            with self.assertRaises(dispatch.Rejected):
                check.validate_plan(self.route, candidate)

    def test_rejects_larger_simulation_and_equal_count_roster_substitution(self):
        producer = next(p for p in self.plan.producers if p.label == "delivery-sim")
        recipe = tuple({"80": "1000", "24": "60"}.get(arg, arg) for arg in producer.argv)
        edited = replace(producer, argv=recipe, traces=replace(producer.traces, cases=((None, 61),) * 1000))
        for altered in (edited, replace(producer, traces=replace(producer.traces, cases=((None, 24),) * 80))):
            candidate = replace(self.plan, producers=tuple(altered if p == producer else p
                                                           for p in self.plan.producers))
            with self.assertRaisesRegex(dispatch.Rejected, "producer inventory or recipe"):
                check.validate_plan(self.route, candidate)
        candidate = self.change_command("added-static", tests=(*ledger.ADDED_TESTS[:-1], ledger.ORIGINAL_TESTS[0]))
        with self.assertRaisesRegex(dispatch.Rejected, "added-static"):
            check.validate_plan(self.route, candidate)
        self.assertEqual((len(ledger.ORIGINAL_TESTS), len(ledger.ADDED_TESTS)), (17, 4))
        self.assertFalse(set(ledger.ORIGINAL_TESTS) & set(ledger.ADDED_TESTS))
        sources = "".join((ROOT / "odin/runhost" / name).read_text() for name in check.RUNHOST_FIXTURES)
        found = set(re.findall(r"@\(test\)\s+(watchproof_\w+)\s*::", sources))
        expected = (*ledger.ORIGINAL_TESTS, *ledger.ADDED_TESTS, check.TAKE_TEST, check.REFILL_TEST)
        self.assertEqual(found, {name.removeprefix("runhost.") for name in expected})

    def test_seeded_take_requires_observed_selection_and_closed_lane(self):
        for selection in (None, ("80.itf.json",), ("1.itf.json", "0.itf.json"), ("0.itf.json",) * 2):
            with self.subTest(selection=selection), self.assertRaisesRegex(dispatch.Rejected, "Take selection"):
                check.make_plan(replace(self.route, seeded_take=selection))
        directory = self.route.directory / "products/delivery-sim"
        directory.mkdir(parents=True, mode=0o700)
        with self.assertRaisesRegex(dispatch.Rejected, "unexpected inventory"):
            check.check_take_lane(self.route, "delivery-sim")
        for n in range(80):
            actions = ("init", "Take") if n == 0 else ("init", "Nudge_Result", "Take")
            seed_trace(directory / f"{n}.itf.json", ops=actions)
        check.check_take_lane(self.route, "delivery-sim")
        with self.assertRaisesRegex(dispatch.Rejected, "Take selection differs"):
            check.check_take_lane(replace(self.route, seeded_take=()), "delivery-sim")

    def test_modes_follow_check_modes_policy(self):
        with patch.dict("os.environ", {"ODIN_CHECK_RELEASE": ""}):
            with self.assertRaisesRegex(dispatch.Rejected, "invalid Watch mode"):
                check.make_plan(replace(self.route, mode=SPEED))
        with patch.dict("os.environ", {"ODIN_CHECK_RELEASE": "1"}):
            plan = check.make_plan(replace(self.route, mode=SPEED))
        self.assertTrue(all(c.mode == SPEED for c in plan.commands))
        self.assertIn(SPEED, next(c for c in plan.commands if c.label == "public-delivery-sim-0").argv)

    def test_missing_full_delivery_witness_identified(self):
        # A fake project interpreter path keeps this test portable across runner Pythons.
        fake_python = private_file(self.root / "project-python", b"synthetic")
        fake_python.chmod(0o700)
        checkout = self.root / "sparse"
        checkout.mkdir()
        route = replace(self.route, python=fake_python, checkout=checkout)
        with self.assertRaisesRegex(dispatch.Rejected, check.DELIVERY_TEST):
            check.native_preflight(route)

    def test_only_actual_sqlite_archive_is_sealed_and_drift_is_refused(self):
        checkout = self.root / "tree"
        old = checkout / "vendor/hako/.raven/libhako_sqlite.a"
        old.parent.mkdir(parents=True)
        private_file(old, b"retired synthetic archive")
        sqlite = checkout / "vendor/hako/lib/libhako_sqlite.a"
        binary = self.root / "public-bin"
        graph = self.root / "public-dependencies.json"

        def pin(path):
            return dispatch.Input(path, dispatch._describe(path)["sha256"])

        files = tuple(checkout / path for path in ("tests/watchproof/replay/main.odin",
                                                    "tests/watchproof/witness/input.odin",
                                                    "tests/watchproof/witness/plan.odin"))
        for path in files:
            path.parent.mkdir(parents=True, exist_ok=True)
            private_file(path, b"synthetic source")
        private_file(binary, b"synthetic executable")
        private_file(graph, json.dumps({"source_files": list(map(str, files)), "load_files": []}).encode())
        with self.assertRaisesRegex(dispatch.Rejected, "vendor/hako/lib/libhako_sqlite.a"):
            check.seal_build(checkout, pin(graph), pin(binary), consumer="public", link_inputs=(pin(old),))
        sqlite.parent.mkdir()
        private_file(sqlite, b"linked synthetic archive")
        with self.assertRaisesRegex(dispatch.Rejected, "missing linked SQLite archive"):
            check.seal_build(checkout, pin(graph), pin(binary), consumer="public", link_inputs=(pin(old),))
        records = check.seal_build(checkout, pin(graph), pin(binary), consumer="public", link_inputs=(pin(sqlite),))
        check.revalidate_inputs(records)
        private_file(sqlite, b"changed linked synthetic archive")
        with self.assertRaisesRegex(dispatch.Rejected, "vendor/hako/lib/libhako_sqlite.a"):
            check.revalidate_inputs(records)

    def public_paths(self, label="evidence"):
        binary = private_file(self.route.public, b"synthetic replay executable")
        lane = self.route.directory / "products/delivery-sim"
        lane.mkdir(parents=True, mode=0o700, exist_ok=True)
        trace = seed_trace(lane / "0.itf.json")
        return binary, trace, self.fixture / "public" / f"{label}.json"

    def test_public_requires_silent_zero_and_revalidates_split_logs(self):
        binary, trace, receipt = self.public_paths()
        with patch.object(check.subprocess, "run") as child, patch("builtins.print") as emit:
            child.return_value.returncode = 0
            check.observe_public("none", binary, trace, receipt)
            self.assertEqual(child.call_args.args[0], (str(binary), str(trace)))
            self.assertIsNot(child.call_args.kwargs["stdout"], child.call_args.kwargs["stderr"])
            emit.assert_called_once_with(check.PUBLIC_LINE, flush=True)
        check.revalidate_public("none", binary, trace, receipt)
        with self.assertRaisesRegex(dispatch.Rejected, "record changed"):
            check.revalidate_public(SPEED, binary, trace, receipt)
        private_file(receipt.with_suffix(".stderr"), b"late diagnostic")
        with self.assertRaisesRegex(dispatch.Rejected, "not silent"):
            check.revalidate_public("none", binary, trace, receipt)

    def test_public_refuses_warm_receipt_or_wrong_trace_before_child(self):
        binary, trace, receipt = self.public_paths()
        with patch.object(check.subprocess, "run") as child:
            seed_trace(trace, stem="refill")
            with self.assertRaisesRegex(dispatch.Rejected, "source or status"):
                check.observe_public("none", binary, trace, receipt)
            seed_trace(trace, rows=24)
            with self.assertRaisesRegex(dispatch.Rejected, "row count"):
                check.observe_public("none", binary, trace, receipt)
            seed_trace(trace)
            private_file(receipt, b"stale")
            with self.assertRaisesRegex(dispatch.Rejected, "stale public observation"):
                check.observe_public("none", binary, trace, receipt)
            child.assert_not_called()

    def test_public_refuses_changed_binary_or_trace_after_observation(self):
        binary, trace, receipt = self.public_paths()
        with patch.object(check.subprocess, "run") as child, patch("builtins.print"):
            child.return_value.returncode = 0
            check.observe_public("none", binary, trace, receipt)
        private_file(binary, b"replacement")
        with self.assertRaisesRegex(dispatch.Rejected, "record changed"):
            check.revalidate_public("none", binary, trace, receipt)
        private_file(binary, b"synthetic replay executable")
        seed_trace(trace, ops=("init", "Take"))
        with self.assertRaisesRegex(dispatch.Rejected, "record changed"):
            check.revalidate_public("none", binary, trace, receipt)

    def test_public_refuses_nonzero_noisy_or_interrupted_child(self):
        for index, (status, stdout, stderr) in enumerate(((2, b"", b""), (-9, b"", b""),
                                                          (0, b"noise", b""), (0, b"", b"noise"))):
            binary, trace, receipt = self.public_paths(f"failure-{index}")

            def fake(argv, *, stdin, stdout, stderr):
                stdout.write(streams[0])
                stderr.write(streams[1])
                return check.subprocess.CompletedProcess(argv, status)

            streams = (stdout, stderr)
            with self.subTest(status=status, streams=streams), patch.object(check.subprocess, "run", fake):
                with self.assertRaisesRegex(dispatch.Rejected, "exit|not silent"):
                    check.observe_public("none", binary, trace, receipt)
            self.assertFalse(receipt.exists())
            self.assertEqual(json.loads(receipt.with_suffix(".outcome").read_bytes())["exit"], status)
        binary, trace, receipt = self.public_paths("spawn-error")
        with patch.object(check.subprocess, "run", side_effect=OSError("synthetic interruption")):
            with self.assertRaisesRegex(OSError, "interruption"):
                check.observe_public("none", binary, trace, receipt)
        self.assertFalse(receipt.exists())

    def test_all_mutation_consumers_require_exact_first_difference(self):
        controls = check.mutation_controls(ROOT)
        self.assertEqual(len(controls), 8)
        for name, (_, before, after, consumer, first) in controls:
            with self.subTest(name=name):
                self.assertTrue(before)
                self.assertNotEqual(before, after)
                if name == "epoch-generation":
                    trace = self.root / consumer
                    failed = f"{trace} step 21 {first}\n".encode()
                    check.mutation_verdict(name, "baseline", 0, b"", b"", trace=trace)
                    check.mutation_verdict(name, "mutant", 1, b"", failed, trace=trace)
                    check.mutation_verdict(name, "restored", 0, b"", b"", trace=trace)
                    with self.assertRaisesRegex(dispatch.Rejected, "first difference"):
                        check.mutation_verdict(name, "mutant", 1, b"", b"earlier error\n" + failed, trace=trace)
                else:
                    procedure = consumer.removeprefix("runhost.") + "_case"
                    diagnostic = (f"[ERROR] --- [2027-01-01 00:00:00] "
                                  f"[watchproof_darwin_test.odin:1:{procedure}()] {first}\n")
                    failed = (f"{diagnostic}Test #1 {consumer} changed state to Failed.\n"
                              "Finished 1 test in 1ms. The test failed.\n").encode()
                    clean = (f"Test #1 {consumer} changed state to Successful.\n"
                             "Finished 1 test in 1ms. The test was successful.\n").encode()
                    check.mutation_verdict(name, "baseline", 0, clean, b"")
                    check.mutation_verdict(name, "mutant", 1, failed, b"")
                    check.mutation_verdict(name, "restored", 0, clean, b"")
                    with self.assertRaisesRegex(dispatch.Rejected, "first difference"):
                        check.mutation_verdict(name, "mutant", 1, failed.replace(first.encode(), b"generic"), b"")
                    with self.assertRaisesRegex(dispatch.Rejected, "first difference"):
                        different_site = failed.replace(b"watchproof_darwin_test.odin", b"other.odin")
                        check.mutation_verdict(name, "mutant", 1, different_site, b"")
                    with self.assertRaises(check.native_tests.Rejected):
                        check.mutation_verdict(name, "mutant", 0, failed, b"")

    def test_original_and_added_runs_partition_each_directed_roster(self):
        for cases, original, added, original_count, added_count in (
            (ledger.DELIVERY, ledger.DELIVERY_ORIGINAL, ledger.DELIVERY_ADDED, 65, 39),
            (ledger.REFILL, ledger.REFILL_ORIGINAL, ledger.REFILL_ADDED, 32, 25),
        ):
            self.assertEqual((len(original), len(added)), (original_count, added_count))
            self.assertTrue(original.isdisjoint(added))
            self.assertEqual(original | added, {name for name, _ in cases})
        self.assertIn("Clock_claim_after_run", ledger.DELIVERY_ORIGINAL)
        self.assertIn("Epoch_dispatch_refusal_projection_run", ledger.DELIVERY_ADDED)

    def test_public_plan_readback_refuses_changed_command_before_reading(self):
        label = "public-delivery-sim-79"
        candidate = self.change_command(label, mode=SPEED)
        with patch.object(check, "revalidate_public") as readback:
            with self.assertRaisesRegex(dispatch.Rejected, label):
                check.revalidate_public_plan(self.route, candidate)
            readback.assert_not_called()

    def test_public_plan_readback_checks_every_public_file(self):
        cases = dict(ledger.DELIVERY)
        commands = [c for c in self.plan.commands if c.label.startswith("public-")]
        binary = private_file(self.route.public, b"synthetic replay executable")
        call_args = []
        with patch.object(check.subprocess, "run") as child, patch("builtins.print"):
            child.return_value.returncode = 0
            for command in commands:
                mode, _, trace_arg, receipt_arg = command.argv[-4:]
                trace, receipt = Path(trace_arg), Path(receipt_arg)
                trace.parent.mkdir(parents=True, exist_ok=True)
                rows = (cases[trace.name.removesuffix(".itf.json")]
                        if trace.parent.name == "delivery-named" else 25)
                seed_trace(trace, rows=rows)
                check.observe_public(mode, binary, trace, receipt)
                call_args.append((mode, binary, trace, receipt))
        self.assertEqual(child.call_count, 184)
        public = self.fixture / "public"
        self.assertEqual(len(list(public.iterdir())), 4 * 184)

        with (patch.object(check.subprocess, "run") as child,
              patch.object(dispatch, "_open_new", side_effect=AssertionError("readback wrote a file")),
              patch.object(check, "revalidate_public", wraps=check.revalidate_public) as readback):
            check.revalidate_public_plan(self.route, self.plan)
            self.assertEqual([call.args for call in readback.call_args_list], call_args)
            child.assert_not_called()

        last_receipt = call_args[-1][-1]
        for suffix in (".json", ".outcome", ".stdout", ".stderr"):
            path = last_receipt.with_suffix(suffix)
            original = path.read_bytes()
            with self.subTest(missing=suffix):
                held = path.rename(self.root / "held")
                try:
                    with self.assertRaisesRegex(dispatch.Rejected, "unexpected inventory"):
                        check.revalidate_public_plan(self.route, self.plan)
                finally:
                    held.rename(path)
            with self.subTest(changed=suffix):
                private_file(path, original + b"changed")
                message = "record changed" if suffix in (".json", ".outcome") else "not silent"
                try:
                    with self.assertRaisesRegex(dispatch.Rejected, message):
                        check.revalidate_public_plan(self.route, self.plan)
                finally:
                    private_file(path, original)

        extra = private_file(public / "extra.stderr", b"")
        with self.assertRaisesRegex(dispatch.Rejected, "unexpected inventory"):
            check.revalidate_public_plan(self.route, self.plan)
        extra.unlink()

        previous_receipt = call_args[-2][-1]
        last_bytes, previous_bytes = last_receipt.read_bytes(), previous_receipt.read_bytes()
        private_file(last_receipt, previous_bytes)
        private_file(previous_receipt, last_bytes)
        with self.assertRaisesRegex(dispatch.Rejected, "record changed"):
            check.revalidate_public_plan(self.route, self.plan)
        private_file(last_receipt, last_bytes)
        private_file(previous_receipt, previous_bytes)

        with patch.dict("os.environ", {"ODIN_CHECK_RELEASE": "1"}):
            speed = replace(self.route, mode=SPEED)
            with self.assertRaisesRegex(dispatch.Rejected, "record changed"):
                check.revalidate_public_plan(speed, check.make_plan(speed))
