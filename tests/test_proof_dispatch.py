"""Offline contracts for the shared dispatch entry points. All children are mocked."""
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import proof_dispatch as dispatch
from proof_dispatch import Command, Dispatch, Input, Mutation, Producer, Rejected, TraceSet, Use


SOURCE = "Model.qnt"
NAMES = ("z_run-0.itf.json", "a_run-1.itf.json")
GOOD = b"Test #0 native.witness changed state to Successful.\nFinished 1 test in 1ms. The test was successful.\n"
FAILED = b"Test #0 native.witness changed state to Failed.\nFinished 1 test in 1ms. The test failed.\n"
MISMATCH = b"injected selected row 2 expected ready got waiting\n"
NAMED = Producer("directed", ("quint", "test", SOURCE, "--match", "_run$", "--backend", "rust",
                              "--seed=12345", "--out-itf", "{output}/{test}-{seq}.itf.json"),
                 TraceSet(("s",), (("z_run", 3), ("a_run", 2)), 12345, 4096),
                 destination="model/named")
SEEDED = Producer("random", ("quint", "run", SOURCE, "--backend", "rust", "--invariant", "safe",
                             "--seed", "12345", "--max-samples", "2", "--n-traces", "2",
                             "--max-steps", "2", "--out-itf", "{output}/run-{seq}.itf.json"),
                  TraceSet(("s",), ((None, 3), (None, 3)), 12345, 4096),
                  destination="model/sim")
CHECK = Producer("typecheck", ("bin/raven", "quint", "check", SOURCE))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def descriptor(path):
    data = path.read_bytes()
    return {"path": str(path), "length": len(data), "sha256": digest(data)}


def trace(rows, run=None, source=SOURCE):
    return json.dumps({"#meta": {"format": "ITF", "source": source if run is None else f"{source}::{run}",
                                "status": "ok"},
                       "vars": ["s"], "states": [{"#meta": {"index": index}, "s": {"step": index}}
                                                for index in range(rows)]}).encode()


class ProofDispatchTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.checkout = self.root / "checkout"
        self.checkout.mkdir()
        self.driver = self.checkout / "check.py"
        self.driver.write_bytes(b"reviewed local driver")
        self.source = self.checkout / SOURCE
        self.source.write_bytes(b"model")
        self.imported = self.checkout / "Import.qnt"
        self.imported.write_bytes(b"import")
        self.output = self.root / "retained"
        self.origin_store = self.root / "origin"
        self.origin_store.mkdir()
        self.binary = self.root / "runner"
        self.binary.write_bytes(b"synthetic executable")
        self.binary.chmod(0o700)
        self.exports = {
            "named": dict(zip(NAMES, (trace(3, "z_run"), trace(2, "a_run")), strict=True)),
            "sim": {f"run-{index}.itf.json": trace(3) for index in range(2)},
        }
        self.origin = SimpleNamespace(__file__=str(self.driver), run=Mock(side_effect=self.restore),
                                      revalidate=Mock(side_effect=self.origin_intact))
        self.enterContext(patch.object(dispatch, "_origin", return_value=self.origin))
        self.enterContext(patch.dict(os.environ, {}, clear=True))
        self.popen = self.enterContext(patch.object(dispatch.subprocess, "Popen"))

    def restore(self, argv, *, outputs, reason):
        products = []
        options = list(argv)
        if outputs is not None:
            index = options.index("--out-itf") + 1
            target = Path(options[index])
            self.assertEqual(target.parent, outputs)
            self.assertEqual(list(outputs.iterdir()), [])
            lane = "named" if argv[1] == "test" else "sim"
            original_dir = self.origin_store / lane
            if not original_dir.exists():
                original_dir.mkdir()
                for name, content in sorted(self.exports[lane].items()):
                    (original_dir / name).write_bytes(content)
            for original in sorted(original_dir.iterdir()):
                (outputs / original.name).write_bytes(original.read_bytes())
                products.append(descriptor(original))
            options[index] = "{traces}/" + target.name
        else:
            options = options[1:]
        return {"inputs": {"argv": options, "files": {
            path.name: {"resolved": path.name, "sha256": digest(path.read_bytes())}
            for path in (self.source, self.imported)}},
                "products": products}

    def origin_intact(self, receipt):
        for entry in receipt["products"]:
            if descriptor(Path(entry["path"])) != entry:
                raise ValueError("original formal product has changed")

    def child(self, output=GOOD, status=0, effect=None):
        def launch(argv, *, stdout, **kwargs):
            self.assertIsInstance(argv, tuple)
            self.assertEqual(kwargs["stdin"], subprocess.DEVNULL)
            self.assertEqual(kwargs["stderr"], subprocess.STDOUT)
            self.assertEqual(kwargs["process_group"], 0)
            self.assertNotIn("HOME", kwargs["env"])
            if effect is not None:
                effect()
            stdout.write(output)
            return SimpleNamespace(wait=Mock(return_value=status), pid=42)
        self.popen.side_effect = launch

    def command(self, label="native", **options):
        parent = self.output / "products" / "model"
        defaults = dict(argv=(str(self.binary), str(parent), "-tests:native.witness"), cwd=self.checkout,
                        env=(("NO_COLOR", "1"),), inputs=(self.driver,), timeout=8,
                        tests=("native.witness",), products=(Use("directed", root=parent), Use("random", root=parent)))
        return Command(label, **{**defaults, **options})

    def plan(self, *, producers=(CHECK, NAMED, SEEDED), commands=None, mutations=(), inputs=None):
        return Dispatch(self.output, checkout=self.checkout, owner="fixture", revision="candidate",
                        inputs=inputs or (self.driver,), producers=producers, commands=commands or (self.command(),),
                        mutations=mutations)

    def produce(self, session):
        for item in (CHECK, NAMED, SEEDED):
            session.produce(item.label)

    def reopen(self, manifest):
        return dispatch.revalidate(manifest, checkout=self.checkout, owner="fixture", revision="candidate")

    def test_pairs_reviewed_products_with_exact_native_invocation_and_closes_manifest(self):
        session = self.plan()
        self.produce(session)
        self.assertEqual(self.origin.run.call_count, 3)
        argv = self.origin.run.call_args_list[1].args[0]
        self.assertEqual(argv[:-1], list(NAMED.argv[:-1]))
        self.assertEqual(Path(argv[-1]).name, "{test}-{seq}.itf.json")
        self.assertEqual(session.product_dir("directed").stat().st_mode & 0o777, 0o700)
        self.assertEqual((session.product_dir("directed") / NAMES[0]).stat().st_mode & 0o777, 0o600)
        self.child()
        session.invoke("native")
        manifest = session.finish()
        self.assertEqual(Path(manifest["path"]).parent, self.output)
        body = self.reopen(manifest)
        self.assertEqual(body["plan"]["producers"], ["typecheck", "directed", "random"])
        self.assertEqual([item["name"] for item in body["producers"][1]["products"]], list(NAMES))
        row, = body["commands"]
        self.assertEqual(row["argv"], list(self.command().argv))
        self.assertEqual(row["cwd"], str(self.checkout))
        self.assertEqual(row["exit"], 0)
        self.assertEqual(Path(row["log"]["path"]).read_bytes(), GOOD)
        self.assertEqual(row["log"]["sha256"], digest(GOOD))
        self.assertEqual([Path(item["path"]).name for item in row["products"]],
                         [*NAMES, "run-0.itf.json", "run-1.itf.json"])
        self.assertEqual(row["inputs"][0]["file"], descriptor(self.binary))
        self.popen.assert_called_once()
        with self.assertRaisesRegex(Rejected, "closed"):
            session.finish()

    def test_wrong_seed_and_duplicate_identity_are_rejected_before_producer(self):
        wrong = replace(NAMED, argv=tuple("--seed=99" if item.startswith("--seed=") else item for item in NAMED.argv))
        for items, message in (((wrong, SEEDED), "invalid ITF producer recipe"),
                               ((NAMED, replace(NAMED, label="duplicate"), SEEDED), "duplicate formal")):
            with self.subTest(message=message), self.assertRaisesRegex(Rejected, message):
                self.plan(producers=items)
        self.origin.run.assert_not_called()

    def test_requires_both_lanes_and_every_product_in_the_consumer_plan(self):
        parent = self.output / "products" / "model" / "named"
        command = self.command(argv=(str(self.binary), str(parent / NAMES[0])),
                               products=(Use("directed", names=(NAMES[0],)),))
        with self.assertRaisesRegex(Rejected, "missing planned consumers"):
            self.plan(commands=(command,))
        with self.assertRaisesRegex(Rejected, "wrong product operands"):
            self.plan(commands=(replace(self.command(), argv=(str(self.binary),)),))
        with self.assertRaisesRegex(Rejected, "requires named and seeded"):
            self.plan(producers=(CHECK, NAMED))
        self.origin.run.assert_not_called()
        session = self.plan()
        session.produce("directed")
        with self.assertRaisesRegex(Rejected, "producer has not completed: random"):
            session.invoke("native")
        with self.assertRaisesRegex(Rejected, "incomplete producers"):
            session.finish()
        self.popen.assert_not_called()

    def test_corrupt_restore_alias_and_receipt_seed_are_refused(self):
        for fault, message in (("swap", "restored bytes"), ("hardlink", "invalid evidence"),
                               ("symlink", "canonical absolute"), ("unlisted", "unexpected inventory"),
                               ("seed", "wrong formal receipt recipe"), ("stale", "stale formal input")):
            with self.subTest(fault=fault):
                self.output = self.root / fault
                session = self.plan()
                self.imported.write_bytes(b"import")

                def restore_with_fault(argv, **kwargs):
                    receipt = self.restore(argv, **kwargs)
                    folder = kwargs["outputs"]
                    first, second = (folder / name for name in NAMES)
                    if fault == "swap":
                        first.write_bytes(second.read_bytes())
                    elif fault in ("symlink", "hardlink"):
                        first.unlink()
                        if fault == "symlink":
                            first.symlink_to(second)
                        else:
                            os.link(second, first)
                    elif fault == "unlisted":
                        (folder / "extra.itf.json").write_bytes(trace(2))
                    elif fault == "seed":
                        receipt["inputs"]["argv"][7] = "--seed=99"
                    else:
                        self.imported.write_bytes(b"stale")
                    return receipt

                self.origin.run.side_effect = restore_with_fault
                with self.assertRaisesRegex(Rejected, message):
                    session.produce("directed")
                self.assertFalse((self.output / "completion.json").exists())

    def test_origin_with_wrong_names_source_or_rows_cannot_supply_a_corpus(self):
        original = self.exports["named"].copy()
        faults = (
            ({"other_run-0.itf.json": original[NAMES[0]], NAMES[1]: original[NAMES[1]]}, "wrong origin products"),
            ({**original, NAMES[0]: trace(3, "a_run")}, "invalid ITF source"),
            ({**original, NAMES[0]: trace(3, "z_run", "Other.qnt")}, "invalid ITF source"),
            ({**original, NAMES[0]: trace(2, "z_run")}, "invalid ITF row count"),
            ({**original, NAMES[0]: trace(3, "z_run").replace(b'"index": 2', b'"index": 1')}, "invalid ITF row index"),
            ({**original, NAMES[0]: trace(3, "z_run").replace(b'"index": 2', b'"index": true')}, "invalid ITF row index"),
            ({**original, NAMES[0]: trace(3, "z_run").replace(b'"s": {', b'"s": null, "s": {')}, "duplicate JSON key"),
            ({**original, NAMES[0]: trace(3, "z_run").replace(b'"step": 0', b'"step": NaN')}, "invalid JSON number"),
        )
        for index, (exports, message) in enumerate(faults):
            with self.subTest(control=message):
                self.origin_store = self.root / f"origin-{index}"
                self.origin_store.mkdir()
                self.output = self.root / f"control-{index}"
                self.exports["named"] = exports
                with self.assertRaisesRegex(Rejected, message):
                    self.plan().produce("directed")

    def test_stale_inputs_and_product_changes_before_and_during_replay(self):
        for fault in ("stale", "before", "during"):
            with self.subTest(fault=fault):
                self.output = self.root / fault
                self.imported.write_bytes(b"import")
                session = self.plan()
                self.produce(session)
                item = session.product_dir("directed") / NAMES[0]
                if fault == "stale":
                    self.imported.write_bytes(b"changed")
                if fault == "before":
                    item.write_bytes(b"wrong product")
                self.child(effect=(lambda: item.write_bytes(b"replaced during run")) if fault == "during" else None)
                previous = self.popen.call_count
                with self.assertRaisesRegex(Rejected, "changed"):
                    session.invoke("native")
                self.assertEqual(self.popen.call_count, previous + (fault == "during"))
                with self.assertRaises(Rejected):
                    session.finish()

    def test_native_gate_refuses_partial_or_wrong_terminal_evidence_and_missing_status(self):
        for index, (output, status) in enumerate((
            (GOOD.splitlines()[0] + b"\n", 0), (GOOD.rsplit(b" ", 1)[0], 0), (GOOD + GOOD, 0),
            (GOOD.replace(b"native.witness", b"native.substitute"), 0), (b"Finished 0 tests in 1ms.\n", 0),
            (GOOD, 5), (GOOD, None), (GOOD, False),
        )):
            with self.subTest(index=index):
                self.output = self.root / f"native-{index}"
                session = self.plan()
                self.produce(session)
                self.child(output, status)
                with self.assertRaisesRegex(Rejected, "child"):
                    session.invoke("native")
                log = self.output / "native" / "native" / "child.log"
                self.assertEqual(log.read_bytes(), output)
                outcome = json.loads(log.with_name("outcome.json").read_bytes())
                self.assertEqual(outcome["log"], descriptor(log))
                self.assertEqual(outcome["exit"], status)
                self.assertIs(type(outcome["exit"]), type(status))
                with self.assertRaises(FileExistsError):
                    session.invoke("native")
                with self.assertRaisesRegex(Rejected, "incomplete commands"):
                    session.finish()

    def test_timeout_reaps_foreground_child_and_preserves_raw_status_and_log(self):
        session = self.plan()
        self.produce(session)
        wait = Mock(side_effect=[subprocess.TimeoutExpired("fixture", 8), -9])

        def launch(argv, *, stdout, **_):
            stdout.write(b"partial output\n")
            return SimpleNamespace(wait=wait, pid=42)

        self.popen.side_effect = launch
        with patch.object(dispatch.os, "killpg") as kill, self.assertRaisesRegex(Rejected, "timeout, -9"):
            session.invoke("native")
        kill.assert_called_once_with(42, dispatch.signal.SIGKILL)
        self.assertEqual(wait.call_count, 2)
        log = self.output / "native" / "native" / "child.log"
        self.assertEqual(log.read_bytes(), b"partial output\n")
        self.assertEqual(json.loads(log.with_name("outcome.json").read_bytes()),
                         {"state": "timeout", "exit": -9, "log": descriptor(log)})

    def test_manifest_detects_corrupt_log_product_origin_or_candidate(self):
        session = self.plan()
        self.produce(session)
        self.child()
        session.invoke("native")
        manifest = session.finish()
        body = self.reopen(manifest)
        paths = (Path(body["commands"][0]["log"]["path"]), session.product_dir("directed") / NAMES[1],
                 Path(body["producers"][1]["origin"]["products"][0]["path"]), Path(manifest["path"]))
        for path in paths:
            with self.subTest(path=path):
                original = path.read_bytes()
                path.write_bytes(b"corrupt")
                with self.assertRaisesRegex(ValueError, "changed"):
                    self.reopen(manifest)
                path.write_bytes(original)
                self.reopen(manifest)
        with self.assertRaisesRegex(Rejected, "stale owner completion"):
            dispatch.revalidate(manifest, checkout=self.checkout, owner="fixture", revision="other")
        with patch.dict(os.environ, {"CI": "true"}), self.assertRaisesRegex(Rejected, "stale owner completion"):
            self.reopen(manifest)

    def test_archived_snapshot_requires_the_independent_pin_and_preserves_basename(self):
        directory = self.root / "historical"
        directory.mkdir(mode=0o700)
        before = self.imported.read_bytes()
        with self.assertRaisesRegex(Rejected, "pinned input changed"):
            dispatch.snapshot(Input(self.imported, digest(b"other")), directory, max_bytes=128)
        self.assertEqual(list(directory.iterdir()), [])
        pin = Input(self.imported, digest(before))
        with self.assertRaisesRegex(Rejected, "invalid evidence file"):
            dispatch.snapshot(pin, directory, max_bytes=1)
        replica = dispatch.snapshot(pin, directory, max_bytes=128)
        path = Path(replica["path"])
        self.assertEqual(path.name, self.imported.name)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.imported.write_bytes(b"changed after custody")
        self.assertEqual(path.read_bytes(), before)

    def test_env_mutant_selector_is_only_present_on_the_expected_failure(self):
        clean = self.command("before")
        serial = (("FIXTURE_MUTANT", "wrong-bounds"),)
        negative = self.command("mutant", exit=1, env=clean.env + serial,
                                select=r"injected .*", lines=(MISMATCH.decode().strip(),))
        restore = replace(clean, label="after")
        mutation = Mutation("environment-control", ("before",), ("mutant",), ("after",), env_key="FIXTURE_MUTANT")
        with self.assertRaisesRegex(Rejected, "leaked mutant selector"):
            self.plan(commands=(clean, negative, replace(restore, env=negative.env)), mutations=(mutation,))
        session = self.plan(commands=(clean, negative, restore), mutations=(mutation,))
        self.produce(session)

        def launch(argv, *, stdout, env, **_):
            selected = env.get("FIXTURE_MUTANT")
            self.assertIn(selected, (None, "wrong-bounds"))
            stdout.write(FAILED + MISMATCH if selected else GOOD)
            return SimpleNamespace(wait=Mock(return_value=int(selected is not None)), pid=42)

        self.popen.side_effect = launch
        session.mutate("environment-control")
        record = self.reopen(session.finish())
        self.assertEqual([row["exit"] for row in record["commands"]], [0, 1, 0])
        self.assertEqual([row["environment"].get("FIXTURE_MUTANT") for row in record["commands"]],
                         [None, digest(b"wrong-bounds"), None])

    def test_source_mutation_requires_exact_failure_and_restores_even_on_failure(self):
        private = self.root / "private"
        private.mkdir(mode=0o700)
        source = private / "source"
        source.write_bytes(b"sig = clean\n")
        source.chmod(0o600)
        pinned = Input(self.driver, digest(self.driver.read_bytes()))
        mutation = Mutation("row-control", ("before",), ("mutant",), ("after",), source, b"clean", b"broken")
        clean = self.command("before", inputs=(source, pinned))
        negative = replace(clean, label="mutant", exit=1, select=r"injected .*", lines=(MISMATCH.decode().strip(),))
        for bad in (True, False):
            with self.subTest(bad=bad):
                self.output = self.root / f"mutation-{bad}"
                product_root = self.output / "products" / "model"
                commands = tuple(replace(entry, argv=self.command().argv, products=(
                    Use("directed", root=product_root), Use("random", root=product_root)))
                    for entry in (clean, negative, replace(clean, label="after")))
                session = self.plan(commands=commands, mutations=(mutation,))
                self.produce(session)
                reports = iter(((b"sig = clean\n", GOOD, 0),
                                (b"sig = broken\n", FAILED + (b"injected different failure\n" if bad else MISMATCH), 1),
                                (b"sig = clean\n", GOOD, 0)))

                def launch(argv, *, stdout, **_):
                    source_bytes, log, exit_code = next(reports)
                    self.assertEqual(source.read_bytes(), source_bytes)
                    stdout.write(log)
                    return SimpleNamespace(wait=Mock(return_value=exit_code), pid=42)

                self.popen.side_effect = launch
                with self.assertRaisesRegex(Rejected, "wrong mutation phase"):
                    session.invoke("mutant")
                if bad:
                    with self.assertRaisesRegex(Rejected, "wrong or incomplete log rows"):
                        session.mutate("row-control")
                    with self.assertRaisesRegex(Rejected, "incomplete commands"):
                        session.finish()
                else:
                    session.mutate("row-control")
                    body = self.reopen(session.finish())
                    self.assertEqual([entry["exit"] for entry in body["commands"]], [0, 1, 0])
                    self.assertNotEqual(body["mutations"][0]["source"]["sha256"],
                                        body["mutations"][0]["changed"]["sha256"])
                self.assertEqual(source.read_bytes(), b"sig = clean\n")


if __name__ == "__main__":
    unittest.main()
