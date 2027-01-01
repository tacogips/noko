"""Offline runner and coordinator regressions with local Git fixtures."""
from collections import Counter
import concurrent.futures
from contextlib import ExitStack, contextmanager, redirect_stderr, redirect_stdout
import io
import importlib.util
import json
import multiprocessing
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import tomllib
import unittest
from unittest.mock import Mock, patch

import completion
import completion_gate
import run_checks as runner

HEAD = "a" * 40
PACKAGES = runner.PACKAGES
RUN = subprocess.run
SNAPSHOT_PIECE = {"id": "snapshot", "title": "Snapshot fixture", "checks": ["verify:parallel-checks"]}
SNAPSHOT_NAME = "r1-snapshot"
EVENT_TIMEOUT = 20


def graph(**tasks):
    return {name: {"depends": list(needs)} for name, needs in tasks.items()}


def row(outcome="passed", code=0):
    return {"outcome": outcome, "exit": code}


class PrivateEnvironmentTests(unittest.TestCase):
    def test_veil_home_survives_home_isolation(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as directory:
            root = Path(directory)
            real_home = root / "user"
            config = real_home / ".config/raven/config.toml"
            config.parent.mkdir(parents=True)
            base = {"XDG_CONFIG_HOME": str(config.parent.parent), "RAVEN_BUILD_ROOT": str(root / "builds"),
                    "QUINT_HOME": str(real_home / ".quint")}
            with patch.object(Path, "home", return_value=real_home):
                scratch = root / "default"
                scratch.mkdir()
                env = runner.private_environment(str(scratch), base)
                self.assertEqual(env["RAVEN_VEIL_HOME"], str(real_home / ".cache/raven/veil"))
                self.assertEqual(Path(env["QUINT_HOME"]), scratch / "home/.quint")

                config.write_text('[veil]\nhome = "~/configured-veil"\n')
                scratch = root / "configured"
                scratch.mkdir()
                env = runner.private_environment(str(scratch), base)
                self.assertNotIn("RAVEN_VEIL_HOME", env)
                copied = Path(env["XDG_CONFIG_HOME"]) / "raven/config.toml"
                self.assertEqual(tomllib.loads(copied.read_text())["veil"]["home"],
                                 str(real_home / "configured-veil"))

                scratch = root / "override"
                scratch.mkdir()
                env = runner.private_environment(str(scratch), dict(base, RAVEN_VEIL_HOME="~/override-veil"))
                self.assertEqual(env["RAVEN_VEIL_HOME"], str(real_home / "override-veil"))


    def check_sdk_copy(self, module, root):
        real_home = root / "user"
        memo = real_home / ".cache/raven/apple"
        memo.mkdir(parents=True)
        (memo / "finished").write_bytes(b"SDK")
        (memo / ".new.x").write_bytes(b"unfinished")
        scratch = root / "default"
        scratch.mkdir()
        with patch.object(Path, "home", return_value=real_home):
            env = module.private_environment(str(scratch), {})
        self.assertIn("NOKO_RAVEN_CACHE", env, "real Raven cache must survive private HOME")
        self.assertEqual(Path(env["NOKO_RAVEN_CACHE"]), memo.parent)
        copied = scratch / "home/.cache/raven/apple"
        self.assertFalse(copied.is_symlink())
        self.assertEqual({p.name for p in copied.iterdir()}, {"finished"})
        self.assertFalse((copied / "finished").is_symlink())
        self.assertFalse((copied / "finished").samefile(memo / "finished"))
        self.assertEqual((copied / "finished").read_bytes(), b"SDK")

        nested = root / "nested"
        nested.mkdir()
        with patch.object(Path, "home", return_value=scratch / "home"):
            env = module.private_environment(str(nested), env)
        self.assertEqual(Path(env["NOKO_RAVEN_CACHE"]), memo.parent)
        self.assertEqual((nested / "home/.cache/raven/apple/finished").read_bytes(), b"SDK")

        incomplete = root / "incomplete"
        incomplete.mkdir()
        def vanish(source, target, **kwargs):
            target.mkdir(parents=True)
            (target / "partial").touch()
            raise FileNotFoundError(source / "finished")
        with patch.object(module.shutil, "copytree", side_effect=vanish):
            module.private_environment(str(incomplete), env)
        self.assertFalse((incomplete / "home/.cache/raven/apple").exists())

    def test_private_home_copies_only_finished_sdk_memo(self):
        with tempfile.TemporaryDirectory() as scratch:
            self.check_sdk_copy(runner, Path(scratch).resolve())

    def test_missing_cache_variable_mutation(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch).resolve()
            source = Path(runner.__file__).read_text()
            before = '    env.setdefault("NOKO_RAVEN_CACHE", cache)'
            self.assertEqual(source.count(before), 1)
            path = root / "run_checks_mutant.py"
            path.write_text(source.replace(before, ""))
            spec = importlib.util.spec_from_file_location(path.stem, path)
            mutant = importlib.util.module_from_spec(spec)
            with patch.object(sys, "path", sys.path[:]):
                spec.loader.exec_module(mutant)
            with self.assertRaisesRegex(AssertionError, "real Raven cache must survive private HOME"):
                self.check_sdk_copy(mutant, root)


class FakeRunner:
    def __init__(self, root, table):
        self.root = root
        self.table = table
        self.events = []
        self.clock = 0
        self.head = HEAD
        self.dirty = ""
        self.fail_build = None
        self.fail_checks = {}
        self.on_call = lambda name: None
        self.control = runner.pool.Control()
        self.output = io.StringIO()
        self.path = root / "report.json"
        self.slot = unittest.mock.MagicMock()

    def git(self, command, _):
        return self.head if command == "rev-parse" else self.dirty

    def shell(self, command, **kwargs):
        if command[0] == "mise":
            names = [name for name in command[4:] if name not in (":::", "--skip-deps")]
            if "--skip-deps" not in command:
                names, checks = runner.closure(self.table, names)
                if checks:
                    raise AssertionError("fake aggregate build would run a check")
            self.events.extend(names)
            self.clock += 2 * len(names)
            kwargs["stdout"].write(b"fake build finished\n")
            return subprocess.CompletedProcess(command, int(self.fail_build in names))
        if command[0] == sys.executable:
            self.events.append("resolve paths")
            return subprocess.CompletedProcess(command, 0, stdout=str(self.root))
        if command[0] == "chmod":
            return subprocess.CompletedProcess(command, 0)
        raise AssertionError(command)

    def call(self, command, **kwargs):
        name = command[-1]
        self.events.append(name)
        env = kwargs["env"]
        assert Path(env["HOME"]).parent == Path(env["TMPDIR"])
        assert env["TMPDIR"] == env["TMP"] == env["TEMP"] == kwargs["tokens"][0]
        kwargs["stdout"].write(b"fake check finished\n")
        self.clock += 1.25
        self.on_call(name)
        status = self.fail_checks.get(name, 0)
        if isinstance(status, Exception):
            raise status
        return status

    def take_slot(self, _):
        self.events.append("slot")
        self.clock += .25
        return self.slot

    def run(self, *args, pool=None, slot=None):
        self.path.unlink(missing_ok=True)
        with ExitStack() as stack:
            for name, value in (("ROOT", self.root), ("tasks", lambda: self.table), ("git", self.git),
                                ("take_slot", slot or self.take_slot)):
                stack.enter_context(patch.object(runner, name, value))
            stack.enter_context(patch.object(runner.pool, "Control", return_value=self.control))
            if pool:
                stack.enter_context(patch.object(runner.pool, "run_jobs", pool))
            stack.enter_context(patch.object(runner.pool, "call", self.call))
            stack.enter_context(patch.object(Path, "home", return_value=self.root))
            stack.enter_context(patch.object(runner.subprocess, "run", self.shell))
            stack.enter_context(patch.object(runner.time, "monotonic", lambda: self.clock))
            stack.enter_context(patch.object(sys, "argv", ["runner", "--jobs", "1", "--report", str(self.path), *args]))
            stack.enter_context(redirect_stdout(self.output))
            stack.enter_context(redirect_stderr(self.output))
            status = runner.main()
        return status, json.loads(self.path.read_text()) if self.path.is_file() else None

    def dispatched(self):
        return [event for event in self.events if event in self.table]


class RunnerTests(unittest.TestCase):
    def setUp(self):
        root = self.enterContext(tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR") or runner.ROOT / ".raven"))
        self.root = Path(root)
        (self.root / ".raven").mkdir()

    def fake(self, table):
        return FakeRunner(self.root, table)

    def test_chain_old_and_new_and_independent_attempts(self):
        fake = self.fake(graph(**{"build:x": (), "verify:k": ("build:x",), "verify:z": ("verify:k",)}))
        self.assertEqual(fake.run("verify:k")[0], 0)
        self.assertEqual(fake.run("--all")[0], 0)
        self.assertEqual(Counter(fake.dispatched()), {"build:x": 2, "verify:k": 2, "verify:z": 1})
        fake.events.clear()
        for _ in range(2):
            start = len(fake.dispatched())
            status, report = fake.run("--integration", HEAD, "verify:k", "verify:k")
            self.assertEqual(status, 0)
            self.assertEqual(fake.dispatched()[start:], ["build:x", "verify:k", "verify:z"])
            self.assertFalse(report["known"]["all"])
            self.assertTrue(report["all"])
            self.assertEqual(set(report["known"]["results"]), {"verify:k"})
            self.assertEqual(report["buildQueueSeconds"], {"builds.log": .25})
            self.assertEqual(report["wallSeconds"], 5.25)
            self.assertEqual(report["buildSeconds"], {"builds.log": 2})
            self.assertEqual(report["results"]["verify:k"]["queueSeconds"], .25)
            self.assertEqual(report["results"]["verify:k"]["executionSeconds"], 1.25)
            self.assertIn("checkoutWaitSeconds", report)

    def test_diamond_and_delta_builds(self):
        fake = self.fake(graph(**{"build:x": (), "build:y": ("build:x",), "verify:base": ("build:x",),
                                  "verify:known": ("verify:base",), "verify:right": ("verify:base", "build:y"),
                                  "verify:top": ("verify:known", "verify:right"), "test:itf": ("verify:base",)}))
        status, report = fake.run("--integration", HEAD, "verify:known", "test:itf")
        self.assertEqual(status, 0)
        self.assertEqual(fake.dispatched(), ["build:x", "verify:base", "verify:known", "test:itf",
                                             "build:y", "verify:right", "verify:top"])
        self.assertEqual(report["buildSeconds"], {"builds.log": 2, "delta-build-1.log": 2})
        self.assertIn("test:itf", report["results"])

    def test_empty_barriers(self):
        fake = self.fake(graph(**{"verify:k": ()}))
        status, report = fake.run("--integration", HEAD)
        self.assertEqual((status, report["known"]["results"], fake.dispatched()), (0, {}, ["verify:k"]))
        fake.events.clear()
        status, report = fake.run("--integration", HEAD, "verify:k")
        self.assertEqual((status, fake.dispatched()), (0, ["verify:k"]))
        self.assertEqual(report["known"]["results"], report["results"])

    def test_missing_requirements_with_no_roots_or_a_failed_build(self):
        fake = self.fake(graph(**{"build:x": (), "verify:k": ("build:x",)}))
        status, report = fake.run("--integration", HEAD, "--missing", "verify:new")
        self.assertEqual(status, 1)
        self.assertEqual(fake.dispatched(), [])
        self.assertEqual(report["failed"], ["verify:new"])
        self.assertEqual(report["results"]["verify:new"]["outcome"], "not run")
        self.assertTrue(report["finished"])
        self.assertFalse(report["all"])
        fake.fail_build = "build:x"
        status, report = fake.run("--integration", HEAD, "--missing", "verify:new", "verify:k")
        self.assertEqual(status, 1)
        self.assertEqual(report["failed"], ["shared builds", "verify:k", "verify:new"])

    def test_drains_independent_failures_and_blocks_dependents(self):
        fake = self.fake(graph(**{"verify:a": (), "verify:b": (), "verify:blocked": ("verify:a",),
                                  "build:delta": (), "verify:z": ("build:delta",)}))
        fake.fail_checks = {"verify:a": subprocess.TimeoutExpired("fake", 1), "verify:b": 7}
        status, report = fake.run("--integration", HEAD, "verify:blocked", "verify:b")
        self.assertEqual(status, 124)
        self.assertFalse(report["all"])
        self.assertTrue(report["finished"])
        self.assertEqual(fake.dispatched(), ["verify:a", "verify:b"])
        self.assertEqual(report["failed"], ["verify:a", "verify:b", "verify:blocked"])
        self.assertEqual(report["results"]["verify:a"]["outcome"], "timed out")
        self.assertEqual(report["results"]["verify:a"]["executionSeconds"], 1.25)
        self.assertNotIn("exit", report["results"]["verify:blocked"])
        completion.validate_report(report, HEAD, False, report["failed"], status)

    def test_package_verdicts_across_failed_builds(self):
        table = graph(**{"build:a": (), PACKAGES: ("build:a",), "build:z": (PACKAGES,),
                         "verify:k": (), "verify:z": ("build:z",)})
        for phase, failed, package in (
            ("aggregate", PACKAGES, "not run"),
            ("aggregate", "build:z", "not run"),
            ("delta", "build:a", "not run"),
            ("delta", PACKAGES, "failed"),
            ("delta", "build:z", "passed"),
        ):
            with self.subTest(phase=phase, failed=failed):
                fake = self.fake(table)
                fake.fail_build = failed
                delta = phase == "delta"
                known = "verify:k" if delta else "verify:z"
                status, report = fake.run("--integration", HEAD, known)
                self.assertEqual(status, 1)
                self.assertIs(report["all"], delta)
                self.assertEqual(report["results"][PACKAGES]["outcome"], package)
                self.assertEqual(report["results"][PACKAGES].get("exit"), {"passed": 0, "failed": 1}.get(package))
                self.assertEqual(report["results"]["verify:z"]["outcome"], "not run")
                self.assertNotIn("verify:z", fake.dispatched())
                completion.validate_report(report, HEAD, delta, {PACKAGES, "verify:z"}, status)

    def test_delta_check_failure_preserves_successful_snapshot(self):
        fake = self.fake(graph(**{"verify:k": (), "verify:z": ("verify:k",)}))
        fake.fail_checks["verify:z"] = 4
        status, report = fake.run("--integration", HEAD, "verify:k")
        self.assertEqual(status, 4)
        self.assertTrue(report["all"])
        self.assertTrue(report["finished"])
        self.assertEqual(report["failed"], ["verify:z"])
        self.assertEqual(report["known"]["failed"], [])
        self.assertEqual(report["known"]["results"]["verify:k"], report["results"]["verify:k"])

    def test_drift_stop_and_missing_result_are_unfinished(self):
        table = graph(**{"verify:k": (), "verify:z": ()})
        for scenario in ("dirty", "wrong head", "git error", "barrier", "end", "stopped", "slot stop", "missing"):
            with self.subTest(scenario=scenario):
                fake = self.fake(table)
                fake.dirty = "modified" if scenario == "dirty" else ""
                fake.head = "other" if scenario == "wrong head" else HEAD
                if scenario == "git error":
                    fake.git = Mock(side_effect=subprocess.CalledProcessError(1, "git"))
                if scenario in ("barrier", "end"):
                    target = "verify:k" if scenario == "barrier" else "verify:z"

                    def change_head(name):
                        if name == target:
                            fake.head = "other"

                    fake.on_call = change_head
                if scenario == "stopped":
                    fake.fail_checks["verify:k"] = runner.pool.Stopped()
                    fake.on_call = lambda _: fake.control.stopping.set()
                slot = Mock(side_effect=runner.pool.Stopped()) if scenario == "slot stop" else None
                pool = Mock(return_value=runner.pool.Result(0, {"verify:k": "passed", "extra": "passed"}))
                status, report = fake.run("--integration", HEAD, "verify:k",
                                          slot=slot, pool=pool if scenario == "missing" else None)
                self.assertNotEqual(status, 0)
                self.assertFalse(report["finished"])
                if scenario != "end":
                    self.assertNotIn("verify:z", fake.dispatched())
                if scenario in ("dirty", "wrong head", "git error", "slot stop", "missing"):
                    self.assertEqual(fake.dispatched(), [])
                if slot:
                    fake.slot.close.assert_not_called()
                self.assertEqual(list(self.root.glob("run.*")), [])
                with runner.take_checkout_lock(runner.pool.Control(), self.root / ".raven"):
                    pass

    def test_cli_and_invalid_graphs(self):
        fake = self.fake(graph(**{"verify:k": (), "test:itf": (), "test:quint": (), "test:release": (), "test:controls": ()}))
        fake.dirty = "modified"
        status, report = fake.run("--all", "ignored")
        self.assertEqual((status, fake.dispatched()), (0, ["verify:k"]))
        self.assertTrue(report["dirty"])
        self.assertTrue(report["all"])
        status, report = fake.run("test:itf")
        self.assertEqual(status, 0)
        self.assertFalse(report["all"])
        self.assertIn("test:itf", report["results"])
        legacy = self.fake(graph(**{"verify:k": (), "verify:z": ("verify:k",)}))
        legacy.fail_checks["verify:k"] = 3
        status, report = legacy.run("verify:z")
        self.assertEqual(status, 3)
        self.assertEqual(legacy.dispatched(), ["verify:k", "verify:z"])
        self.assertEqual(report["failed"], ["verify:k"])
        for args in ((), ("unknown",), ("--all", "--integration", HEAD), ("--missing", "foo", "verify:k"),
                     ("--jobs", "5"), ("--integration", HEAD, "--missing", "verify:k")):
            with self.subTest(args=args), self.assertRaises(SystemExit) as raised:
                fake.dirty = ""
                fake.run(*args)
            self.assertEqual(raised.exception.code, 2)
        for table in (graph(**{"verify:k": ("missing",)}), graph(**{"verify:k": ("verify:k",)}),
                      graph(**{"verify:k": ("build:x",), "build:x": ("verify:z",), "verify:z": ()})):
            fake = self.fake(table)
            with self.assertRaises(SystemExit) as raised:
                fake.run("--integration", HEAD, "verify:k")
            self.assertEqual(raised.exception.code, 2)
            self.assertFalse(json.loads(fake.path.read_text())["finished"])
            self.assertEqual(fake.events, [])

    def handover_roots(self):
        handover = (runner.ROOT / "docs/migration/handover-2026-12-26.md").read_text()
        lines = [line for line in handover.splitlines() if line.startswith("Checks:")]
        self.assertEqual(len(lines), 7)
        known = sorted(set(re.findall(r"`((?:test|verify):[^`]+)`", "\n".join(lines))))
        self.assertEqual(len(known), 129)
        return known

    def compare_dispatches(self, table, known, *, pool=None):
        legacy = self.fake(table)
        self.assertEqual(legacy.run(*known, pool=pool)[0], 0, legacy.output.getvalue())
        legacy_known = legacy.dispatched()
        self.assertEqual(legacy.run("--all", pool=pool)[0], 0, legacy.output.getvalue())
        legacy_all = legacy.dispatched()[len(legacy_known):]

        integrated = self.fake(table)
        status, report = integrated.run("--integration", HEAD, *known, pool=pool)
        self.assertEqual(status, 0, integrated.output.getvalue())
        dispatches = integrated.dispatched()
        self.assertCountEqual(dispatches, set(legacy_known) | set(legacy_all))
        return legacy_known, legacy_all, dispatches, report, legacy.clock

    def test_round_one_dispatch_counts(self):
        known = self.handover_roots()
        # Representative workload sizes from docs/migration/speed-runner.md#reproduction.
        tasks = {
            "builds:prepare": (),
            "noko:raven-bootstrap": ("builds:prepare",),
            "build:hako-sqlite": ("builds:prepare",),
            "build:http-tls": ("builds:prepare",),
            "build:cli": ("builds:prepare",),
            "noko:raven": ("noko:raven-bootstrap", "build:hako-sqlite", "build:http-tls"),
            PACKAGES: ("builds:prepare", "build:http-tls"),
            "build:noko-check": ("builds:prepare", "build:hako-sqlite", "build:http-tls"),
            "verify:verdicts": ("noko:raven",),
        }
        tasks.update((name, (PACKAGES, "build:noko-check")) for name in known)
        for name in ("verify:delegate-agents", "verify:research-mesh"):
            self.assertIn(name, known)
            tasks[name] += ("verify:verdicts",)
        tasks[known[0]] += ("build:cli",)
        for index in range(159):
            tasks[f"verify:extra-{index:03d}"] = (known[0], "build:noko-check")

        legacy_known, legacy_all, integrated, report, legacy_seconds = self.compare_dispatches(graph(**tasks), known)

        def counts(names):
            checks = sum(runner.is_check(name) for name in names)
            return checks, len(names) - checks

        self.assertEqual(counts(legacy_known), (130, 8))
        self.assertEqual(counts(legacy_all), (289, 8))
        self.assertEqual(counts(legacy_known + legacy_all), (419, 16))
        self.assertEqual(counts(integrated), (289, 8))
        self.assertCountEqual(integrated[:len(legacy_known)], legacy_known)
        self.assertEqual(counts(integrated[len(legacy_known):]), (159, 0))
        self.assertEqual(len(report["known"]["results"]), 131)
        self.assertEqual((legacy_seconds, report["wallSeconds"]), (661.0, 449.75))
        print("Round one: checks 419 -> 289, builds 16 -> 8, simulated seconds 661.0 -> 449.75")

    def test_current_graph_dispatches(self):
        table = tomllib.loads((runner.ROOT / "mise.toml").read_text())["tasks"]
        known = [name for name in self.handover_roots() if name in table]
        self.assertTrue(known)
        dependencies = {name: [entry.split()[0] for entry in task.get("depends", [])]
                        for name, task in table.items()}

        def closure(roots):
            pending = list(roots)
            visited = set()
            while pending:
                name = pending.pop()
                if name in visited:
                    continue
                self.assertIn(name, dependencies, f"unresolved dependency {name}")
                visited.add(name)
                pending.extend(dependencies[name])
            return visited

        def is_check(name):
            return name.startswith(("test:", "verify:")) and name not in ("verify:packages", "test:release", "test:controls")

        all_roots = [name for name in table if is_check(name) and name not in ("test:itf", "test:quint")]
        known_tasks = closure(known)
        all_tasks = closure(all_roots)
        full_tasks = known_tasks | all_tasks
        delta_tasks = all_tasks - known_tasks

        run_jobs = Mock(wraps=runner.pool.run_jobs)
        legacy_known, legacy_all, integrated, report, _ = self.compare_dispatches(table, known, pool=run_jobs)
        self.assertCountEqual(legacy_known, known_tasks)
        self.assertCountEqual(legacy_all, all_tasks)
        self.assertCountEqual(integrated[:len(known_tasks)], known_tasks)
        self.assertCountEqual(integrated[len(known_tasks):], delta_tasks)
        for names in (legacy_known, legacy_all, integrated):
            positions = {name: index for index, name in enumerate(names)}
            for name in names:
                for need in dependencies[name]:
                    self.assertLess(positions[need], positions[name], f"{need} must precede {name}")

        batches = [{name for name in phase if is_check(name)}
                   for phase in (known_tasks, all_tasks, known_tasks, delta_tasks)]
        batches = [batch for batch in batches if batch]
        self.assertEqual(run_jobs.call_count, len(batches))
        for call, batch in zip(run_jobs.call_args_list, batches):
            jobs = call.args[0]
            self.assertCountEqual([job.name for job in jobs], batch)
            for job in jobs:
                self.assertCountEqual(job.needs, [need for need in dependencies[job.name] if need in batch],
                                      job.name)

        for phase_report, tasks in ((report["known"], known_tasks), (report, full_tasks)):
            self.assertEqual(set(phase_report["results"]),
                             {name for name in tasks if is_check(name) or name == "verify:packages"})

    def test_checkout_lock_contenders_wait_without_slots(self):
        raven = self.root / ".raven"
        other = self.root / "other-raven"
        other.mkdir()
        for stop in (False, True):
            with self.subTest(stop=stop):
                fake = self.fake(graph(**{"build:x": (), "verify:k": ("build:x",)}))
                waiting = threading.Event()
                wait = fake.control.stopping.wait

                def observe_wait(seconds):
                    waiting.set()
                    return wait(seconds)

                held = runner.take_checkout_lock(runner.pool.Control(), raven)
                with concurrent.futures.ThreadPoolExecutor(1) as threads, \
                        patch.object(fake.control.stopping, "wait", observe_wait):
                    try:
                        task = threads.submit(fake.run, "verify:k")
                        self.assertTrue(waiting.wait(5))
                        self.assertEqual(fake.events, [])
                        fake.slot.close.assert_not_called()
                        with runner.take_checkout_lock(fake.control, other):
                            self.assertFalse(task.done())
                        if stop:
                            fake.control.stopping.set()
                            self.assertEqual(task.result(timeout=5), (1, None))
                            self.assertEqual(fake.events, [])
                        else:
                            fake.clock += .75
                    finally:
                        held.close()
                    if not stop:
                        status, data = task.result(timeout=5)
                        self.assertEqual(status, 0)
                        self.assertEqual(data["checkoutWaitSeconds"], .75)
                        self.assertEqual(fake.events, ["slot", "build:x", "resolve paths", "slot", "verify:k"])
                with runner.take_checkout_lock(runner.pool.Control(), raven):
                    pass
                self.assertTrue((raven / "check-runner.lock").is_file())


def report(results, *, full=False, status=0, **fields):
    return dict({"commit": HEAD, "dirty": False, "all": full, "finished": True, "runnerExit": status,
                 "results": results, "failed": sorted(n for n in results if results[n]["outcome"] != "passed")},
                **fields)


class CoordinatorTests(unittest.TestCase):
    def setUp(self):
        folder = self.enterContext(tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR") or runner.ROOT / ".raven"))
        self.folder = Path(folder)
        self.table = graph(**{"verify:old": (), "verify:current": (), "verify:renamed": (), "verify:check-modes": (),
                              PACKAGES: (), "verify:z": (PACKAGES,)})
        self.revision, self.dirty = HEAD, ""
        self.invocations = []
        self.child = self.green
        self.enterContext(patch.object(completion, "WORK", self.folder))
        self.enterContext(patch.object(completion, "git", self.git))
        self.enterContext(patch.object(completion, "say"))
        self.enterContext(patch.object(completion.subprocess, "run", self.shell))

    def git(self, command, _):
        return self.revision if command == "rev-parse" else self.dirty

    def green(self, path, selected):
        known = report({name: row() for name in selected["partial"]})
        final = report({name: row() for name in selected["full"]}, full=True, known=known)
        completion.save(path, final)
        return 0

    def shell(self, command, **_):
        if "-c" in command:
            self.selected = runner.round_graph(self.table, *json.loads(command[-1]))
            return subprocess.CompletedProcess(command, 0, stdout=json.dumps(self.selected))
        path = Path(command[command.index("--report") + 1])
        self.assertFalse(path.exists())
        self.assertEqual(command[command.index("--integration") + 1], HEAD)
        tail = command[command.index("--report") + 2:]
        self.assertEqual(tail, [arg for name in self.selected["missing"] for arg in ("--missing", name)]
                         + self.selected["known"])
        self.invocations.append((path, self.selected))
        return subprocess.CompletedProcess(command, self.child(path, self.selected))

    def check(self, state, *slices, number=1):
        completion.check_round(state, {"slices": slices}, number)

    def test_missing_history_survives_only_current_obligations(self):
        state = {"suite": {"stale": True}, "suiteReport": "stale",
                 "knownFailures": ["verify:old", "verify:abandoned", "shared builds"]}

        def missing_only(path, selection):
            partial = {name: row() for name in selection["partial"]}
            partial.update((name, {"outcome": "not run"}) for name in selection["missing"])
            completion.save(path, report(partial, status=1))
            return 1

        self.child = missing_only
        self.check(state, {"newChecks": ["verify:new"]})
        self.assertEqual(self.selected["known"], ["verify:old"])
        self.assertEqual(state["knownFailures"], ["verify:new"])
        self.assertNotIn("suite", state)
        self.assertNotIn("suiteReport", state)
        self.check(state, {"newChecks": ["verify:new"]}, number=2)
        self.assertEqual(self.selected["known"], [])
        self.assertEqual(self.selected["missing"], ["verify:new"])
        self.assertEqual(state["knownFailures"], ["verify:new"])
        state["knownFailures"] += ["verify:old", "verify:abandoned", "shared builds"]
        self.child = self.green
        self.check(state, {"checks": ["verify:current"], "newChecks": ["verify:renamed"]}, number=3)
        self.assertEqual(self.selected["known"], ["verify:current", "verify:old", "verify:renamed"])
        self.assertEqual(self.selected["missing"], [])
        self.assertEqual(state["knownFailures"], [])
        partial = completion.load(Path(state["checks"]))
        self.assertEqual(partial, completion.load(self.invocations[-1][0])["known"])
        self.assertEqual(completion.load(Path(state["suiteReport"])), state["suite"])
        self.assertEqual(len(self.invocations), 3)

    def test_retry_ignores_stale_report_and_keeps_state_on_infrastructure_error(self):
        state = {"checks": "previous", "knownFailures": ["verify:old"], "history": [{"round": 0}]}
        self.check(state)
        previous = dict(state)
        canonical = completion.load(Path(state["checks"]))
        modes = ("absent", "nonzero green", "signal", "wrong head", "dirty end", "unfinished",
                 "missing with extra", "failed array", "bad snapshot", "green partial")
        for mode in modes:
            with self.subTest(mode=mode):
                def broken(path, selection):
                    if mode == "absent":
                        return 1
                    self.green(path, selection)
                    final = completion.load(path)
                    if mode == "nonzero green":
                        return 1
                    if mode == "signal":
                        return -15
                    if mode == "wrong head":
                        final["commit"] = "other"
                    if mode == "dirty end":
                        self.dirty = "edited"
                    if mode == "unfinished":
                        final["finished"] = False
                    if mode == "missing with extra":
                        del final["results"][PACKAGES]
                        final["results"]["extra"] = row()
                    if mode == "failed array":
                        final["failed"] = ["spurious"]
                    if mode == "bad snapshot":
                        final["known"]["results"]["verify:old"] = row("failed", 1)
                    if mode == "green partial":
                        final = final["known"]
                    completion.save(path, final)
                    return 0

                self.child = broken
                with self.assertRaisesRegex(RuntimeError, "integration evidence rejected"):
                    self.check(state, {"checks": ["verify:old"]})
                self.assertEqual(state, previous)
                self.assertEqual(completion.load(Path(state["checks"])), canonical)
                self.dirty = ""
        paths = [path for path, _ in self.invocations]
        self.assertEqual(len(set(paths)), len(paths))
        self.dirty = "edited"
        with self.assertRaisesRegex(RuntimeError, "clean checkout"):
            self.check(state)
        self.assertEqual(len(self.invocations), len(paths))

    def test_failed_suite_updates_history_and_keeps_blocked_rows(self):
        state = {}

        def failed(path, selection):
            self.green(path, selection)
            final = completion.load(path)
            final["results"].update({PACKAGES: row("failed", 6), "verify:z": {"outcome": "not run", "exit": None}})
            completion.save(path, dict(final, runnerExit=1, failed=[PACKAGES, "verify:z"]))
            return 1

        self.child = failed
        self.check(state, {"checks": ["verify:old"]})
        self.assertEqual(state["knownFailures"], [PACKAGES, "verify:z"])
        self.assertEqual(completion.load(Path(state["checks"]))["failed"], [])
        self.assertEqual(state["suite"]["failed"], state["knownFailures"])

    def test_parent_requires_valid_rows_and_explained_failure(self):
        valid = {PACKAGES: row("failed", 1), "verify:blocked": {"outcome": "not run"}}
        completion.validate_report(report(valid, status=1), HEAD, False, valid, 1)
        for bad in ({PACKAGES: row("failed", True)}, {PACKAGES: {"outcome": "failed"}},
                    {PACKAGES: row("failed", 0)}, {PACKAGES: row("not run", None)},
                    {PACKAGES: row("not run", 1)}, {"extra": row("failed", 1)},
                    {PACKAGES: row("passed", False)}, {PACKAGES: row("stopped", None)}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                results = {"verify:blocked": {"outcome": "not run"}, **bad}
                completion.validate_report(report(results, status=1), HEAD, False, valid, 1)
        with self.assertRaises(ValueError):
            completion.validate_report(report({}, status=True), HEAD, False, (), 1)
        with self.assertRaises(ValueError):
            completion.validate_report(report({PACKAGES: row("failed", 1)}, status=1),
                                       HEAD, False, {PACKAGES}, 1, {PACKAGES})

    def test_final_plan_gate_rejects_bad_legacy_evidence(self):
        plan = {"complete": True, "commit": HEAD, "slices": [], "evidence": dict.fromkeys(range(5), "proof")}
        results = {name: row() for name in runner.round_graph(self.table, [], [])["full"]}
        suite = report(results, full=True)
        no_check = {name: value for name, value in results.items() if name != "verify:check-modes"}
        failed_check = {**results, "verify:check-modes": row("failed", 1)}
        with patch.object(completion_gate, "git", self.git):
            body = {"commit": HEAD, "exit": 0, "log": __file__}
            self.assertTrue(completion_gate.plan_errors(plan, {"suite": suite}, self.table))
            self.assertEqual(completion_gate.plan_errors(plan, {"suite": suite, "testBody": body}, self.table), [])
            for bad in (dict(suite, runnerExit=1), dict(suite, results={**no_check, "extra": row()}),
                        dict(suite, results=failed_check), dict(suite, all=1), dict(suite, finished=1),
                        dict(suite, failed=None), dict(suite, results=None), dict(suite, dirty=0),
                        dict(suite, runnerExit=False), dict(suite, results={**results, "extra": row("passed", False)}),
                        dict(suite, results={n: r for n, r in results.items() if n != PACKAGES})):
                with self.subTest(bad=bad):
                    self.assertTrue(completion_gate.plan_errors(plan, {"suite": bad, "testBody": body}, self.table))
            for key in ("commit", "all", "finished", "dirty", "failed", "runnerExit", "results"):
                self.assertTrue(completion_gate.plan_errors(
                    plan, {"suite": {k: v for k, v in suite.items() if k != key}, "testBody": body}, self.table))
            self.dirty = "edited"
            self.assertTrue(completion_gate.plan_errors(plan, {"suite": suite, "testBody": body}, self.table))


def fixture_git(root, *args):
    return RUN(["git", *args], cwd=root, check=True, capture_output=True, text=True).stdout.strip()


def snapshot_shell(command, *, setup=None, **kwargs):
    if command[0] == "mise":
        if setup is not None:
            setup(command, Path(kwargs["cwd"]))
        return subprocess.CompletedProcess(command, 0)
    if Path(command[0]).name == "raven":
        expected = [str(completion.ROOT / "bin/raven"), "builds", "path"]
        target = kwargs.get("cwd")
        if (command != expected or not isinstance(target, Path)
                or target.parent != completion.COPIES or not target.is_dir()):
            raise AssertionError(f"unexpected Raven invocation {command!r}, cwd={target!r}")
        path = target.parent / "builds" / target.name
        return subprocess.CompletedProcess(command, 0, stdout=str(path) + "\n")
    return RUN(command, **kwargs)


@contextmanager
def snapshot_coordinator(root, copies, **overrides):
    with patch.multiple(completion, ROOT=root, COPIES=copies, WORK=root / ".raven/completion", **overrides):
        yield


def next_event(pipe):
    if not pipe.poll(EVENT_TIMEOUT):
        raise AssertionError("timed out waiting for the fixture process")
    return pipe.recv()


def snapshot_process(pipe, root, copies, topic, mode):
    """Run one real coordinator operation in a fresh interpreter."""
    flock = completion.fcntl.flock

    def observe_lock(fd, operation):
        try:
            flock(fd, operation | completion.fcntl.LOCK_NB)
        except BlockingIOError:
            pipe.send(("contended",))
            flock(fd, operation)

    def barrier(event):
        pipe.send((event,))
        if next_event(pipe) != "continue":
            raise AssertionError(f"invalid release for {event}")

    def setup(command, _):
        if mode == "pause copy" and command == ["mise", "run", "build:cli"]:
            barrier("build")

    def shell(command, **kwargs):
        if command[0] == "cp" and mode == "pause copy":
            item = Path(command[-1]) / "item"
            shutil.copy2(root / "item", item)
            old = item.read_bytes()
            barrier("copied old item")
            done = RUN(command, **kwargs)
            if item.read_bytes() != old:
                item.write_bytes(old)
            return done
        if command[:4] == ["git", "checkout", "-q", "-B"] and mode == "pause copy":
            # The branch must be assigned before a waiting contender can resume inspection.
            with (root / ".git/noko-completion.lock").open("rb") as observer:
                try:
                    flock(observer, completion.fcntl.LOCK_EX | completion.fcntl.LOCK_NB)
                except BlockingIOError:
                    pass
                else:
                    raise AssertionError("snapshot branch assigned after releasing the reservation lock")
        if command[:3] == ["git", "submodule", "update"] and mode == "pause merge":
            barrier("submodule update")
        return snapshot_shell(command, setup=setup, **kwargs)

    with pipe, snapshot_coordinator(root, copies), patch.object(completion.subprocess, "run", shell):
        with patch.object(completion.fcntl, "flock", observe_lock):
            try:
                if mode in ("merge", "pause merge"):
                    outcome = {"commit": fixture_git(topic, "rev-parse", "HEAD"), "accepted": True}
                    completion.fetch_slice(SNAPSHOT_PIECE, SNAPSHOT_NAME, topic, outcome)
                    pipe.send(("merged", outcome["merged"]))
                else:
                    target = completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)
                    pipe.send(("copied", str(target)))
            except RuntimeError as error:
                pipe.send(("refused", str(error)))


class SnapshotTests(unittest.TestCase):
    def setUp(self):
        scratch = self.enterContext(tempfile.TemporaryDirectory(
            dir=os.environ.get("TMPDIR") or runner.ROOT / ".raven"))
        self.scratch = Path(scratch).resolve()
        home = self.scratch / "home"
        home.mkdir()
        env = {key: val for key, val in os.environ.items() if not key.startswith("GIT_")}
        env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"),
                   GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT="0",
                   GIT_AUTHOR_NAME="Fixture", GIT_AUTHOR_EMAIL="fixture@example.invalid",
                   GIT_COMMITTER_NAME="Fixture", GIT_COMMITTER_EMAIL="fixture@example.invalid")
        self.enterContext(patch.dict(os.environ, env, clear=True))
        self.root = self.scratch / "source root"
        self.copies = self.scratch / "slice copies"
        self.topic = self.scratch / "topic"
        self.target = self.copies / SNAPSHOT_NAME
        self.marker = self.target / ".raven/completion/slice.json"
        self.repo(self.root)
        self.head = fixture_git(self.root, "rev-parse", "HEAD")
        fixture_git(self.root, "clone", "-q", "--no-local", str(self.root), str(self.topic))
        (self.topic / "item").write_text("new\n")
        fixture_git(self.topic, "commit", "-qam", "new content")
        self.new = fixture_git(self.topic, "rev-parse", "HEAD")
        (self.root / ".raven/completion").mkdir(parents=True)
        self.agent = Mock(return_value=False)
        self.enterContext(snapshot_coordinator(self.root, self.copies, riela=self.agent))

    def repo(self, path):
        path.mkdir()
        fixture_git(path, "init", "-q", "-b", "main")
        (path / ".gitignore").write_text(".raven\n_apalache-out\n.riela\n/bin/\n")
        exe = path / "bin/raven"
        exe.parent.mkdir()
        exe.write_text("#!/bin/sh\nexit 99\n")
        exe.chmod(0o700)
        (path / "item").write_text("old\n")
        fixture_git(path, "add", ".")
        fixture_git(path, "commit", "-qm", "initial")

    def process(self, mode, *, root=None, copies=None):
        ctx = multiprocessing.get_context("spawn")
        parent, child = ctx.Pipe()
        process = ctx.Process(target=snapshot_process,
                              args=(child, root or self.root, copies or self.copies, self.topic, mode))
        process.start()
        child.close()

        def reap():
            try:
                try:
                    parent.send("continue")
                except (BrokenPipeError, EOFError, OSError):
                    pass
                process.join(3)
                if process.is_alive():
                    process.terminate()
                    process.join(3)
                    if process.is_alive():
                        process.kill()
                        process.join()
                self.assertEqual(process.exitcode, 0, mode)
            finally:
                parent.close()
                process.close()

        self.addCleanup(reap)
        return parent

    def clean(self, root):
        return fixture_git(root, "--no-optional-locks", "status", "--porcelain=v1",
                           "--untracked-files=all", "--ignore-submodules=none")

    def assert_snapshot(self, target, head):
        self.assertEqual(fixture_git(self.root, "rev-parse", "HEAD"), head)
        self.assertEqual(fixture_git(target, "rev-parse", "HEAD"), head)
        self.assertEqual(self.clean(self.root), "")
        self.assertEqual(self.clean(target), "")
        self.assertEqual((target / "item").read_text().strip(), fixture_git(self.root, "show", f"{head}:item"))
        info = json.loads((target / ".raven/completion/slice.json").read_text())
        self.assertEqual(info, dict(SNAPSHOT_PIECE, base=head))

    def assert_unadmitted(self, message, shell=snapshot_shell, *, number=1):
        with patch.object(completion.subprocess, "run", shell), self.assertRaisesRegex(RuntimeError, message):
            completion.run_slice(SNAPSHOT_PIECE, number)
        marker = self.copies / f"r{number}-snapshot/.raven/completion/slice.json"
        self.assertFalse(os.path.lexists(marker))
        self.agent.assert_not_called()

    def advance_main(self):
        fixture_git(self.root, "fetch", "-q", str(self.topic), self.new)
        fixture_git(self.root, "merge", "-q", "--ff-only", self.new)

    def test_copy_holds_merge_then_stale_admission_fails(self):
        copying = self.process("pause copy")
        self.assertEqual(next_event(copying), ("copied old item",))
        merging = self.process("merge", copies=self.scratch / "merge-copies")
        event = next_event(merging)
        # Let a lockless implementation finish the mixed copy as well.
        copying.send("continue")
        self.assertEqual(event, ("contended",))
        self.assertEqual(next_event(copying), ("build",))
        self.assertEqual(next_event(merging), ("merged", True))
        copying.send("continue")
        refused = next_event(copying)
        self.assertEqual(refused[0], "refused")
        self.assertIn("stale", refused[1])
        self.assertFalse(os.path.lexists(self.marker))
        self.assertEqual(fixture_git(self.target, "rev-parse", "HEAD"), self.head)
        self.assertEqual(self.clean(self.target), "")
        with patch.object(completion.subprocess, "run", snapshot_shell):
            fresh = completion.copy_checkout("r2-snapshot", SNAPSHOT_PIECE)
        head = fixture_git(self.root, "rev-parse", "HEAD")
        self.assertEqual(fixture_git(self.root, "show", "HEAD:item"), "new")
        self.assert_snapshot(fresh, head)

    def test_merge_holds_copy_until_submodule_update_and_other_root_progresses(self):
        merging = self.process("pause merge")
        self.assertEqual(next_event(merging), ("submodule update",))
        copying = self.process("copy")
        self.assertEqual(next_event(copying), ("contended",))
        self.assertFalse(self.target.exists())
        other = self.scratch / "other"
        self.repo(other)
        other_copies = self.scratch / "other-copies"
        independent = self.process("copy", root=other, copies=other_copies)
        self.assertEqual(next_event(independent), ("copied", str(other_copies / SNAPSHOT_NAME)))
        merging.send("continue")
        self.assertEqual(next_event(merging), ("merged", True))
        self.assertEqual(next_event(copying), ("copied", str(self.target)))
        self.assert_snapshot(self.target, fixture_git(self.root, "rev-parse", "HEAD"))

    def test_manual_git_can_leave_a_mixed_or_stale_clean_copy(self):
        for mixed in (True, False):
            with self.subTest(mixed=mixed):
                def shell(command, **kwargs):
                    if command[0] != "cp":
                        return snapshot_shell(command, **kwargs)
                    dest = Path(command[-1])
                    old = (self.root / "item").read_bytes()
                    if mixed:
                        self.advance_main()
                    done = RUN(command, **kwargs)
                    if mixed:
                        (dest / "item").write_bytes(old)
                        self.assertEqual(fixture_git(dest, "rev-parse", "HEAD"), self.new)
                        self.assertEqual(self.clean(dest), "M item")
                    else:
                        self.advance_main()
                        self.assertEqual(fixture_git(dest, "rev-parse", "HEAD"), self.head)
                        self.assertEqual(self.clean(dest), "")
                    return done

                self.assert_unadmitted("stale", shell, number=1 if mixed else 2)
                self.assertEqual(self.clean(self.root), "")
                fixture_git(self.root, "reset", "-q", "--hard", self.head)
        with patch.object(completion.subprocess, "run", snapshot_shell):
            fresh = completion.copy_checkout("r3-snapshot", SNAPSHOT_PIECE)
        self.assert_snapshot(fresh, self.head)

    def test_rejects_source_dirt_and_git_updates(self):
        (self.root / "item").write_text("unstaged\n")
        self.assert_unadmitted("local changes")
        fixture_git(self.root, "add", "item")
        self.assert_unadmitted("local changes", number=2)
        fixture_git(self.root, "reset", "-q", "--hard", self.head)
        (self.root / "untracked").touch()
        self.assert_unadmitted("local changes", number=3)
        (self.root / "untracked").unlink()
        for number, path in enumerate(("index.lock", "MERGE_HEAD"), 4):
            lock = self.root / ".git" / path
            lock.write_text(self.head + "\n")
            try:
                self.assert_unadmitted("Git update in progress", number=number)
            finally:
                lock.unlink()

    def test_rejects_dirty_submodule_with_ignore_config(self):
        submodule = self.scratch / "submodule"
        self.repo(submodule)
        fixture_git(self.root, "-c", "protocol.file.allow=always", "submodule", "add", "-q",
                    str(submodule), "vendor/fixture")
        fixture_git(self.root, "config", "submodule.vendor/fixture.ignore", "all")
        fixture_git(self.root, "commit", "-qm", "add fixture submodule")
        (self.root / "vendor/fixture/untracked").touch()
        self.assertEqual(fixture_git(self.root, "status", "--porcelain"), "")
        self.assert_unadmitted("local changes")

    def test_validates_copy_before_checkout_and_again_after_setup(self):
        for number, fault in enumerate(("copy dirt", "copy lock", "copy Git alias", "build dirt",
                                        "build ref", "build output", "replacement"), 1):
            with self.subTest(fault=fault):
                setup = []

                def shell(command, **kwargs):
                    if command[0] == "cp":
                        result = RUN(command, **kwargs)
                        dest = Path(command[-1])
                        if fault == "copy dirt":
                            (dest / "item").write_text("wrong\n")
                        elif fault == "copy lock":
                            (dest / ".git/index.lock").touch()
                        elif fault == "copy Git alias":
                            (dest / ".git").rename(dest / ".local-git")
                            (dest / ".git").symlink_to(self.root / ".git", target_is_directory=True)
                        return result
                    if command[0] == "mise":
                        setup.append(command)
                    if command == ["mise", "run", "build:cli"]:
                        target = Path(kwargs["cwd"])
                        if fault == "build dirt":
                            (target / "item").write_text("edited during build\n")
                        elif fault == "build ref":
                            fixture_git(target, "fetch", "-q", str(self.topic), self.new)
                            fixture_git(target, "reset", "-q", "--hard", self.new)
                            self.assertEqual(self.clean(target), "")
                        elif fault == "build output":
                            (target / ".raven").rmdir()
                            (target / ".raven").symlink_to(self.root / ".raven", target_is_directory=True)
                        elif fault == "replacement":
                            target.rename(target.with_name(target.name + "-saved"))
                            shutil.copytree(target.with_name(target.name + "-saved"), target)
                    return snapshot_shell(command, **kwargs)

                message = {"copy dirt": "local changes", "copy lock": "Git update in progress",
                           "copy Git alias": "independent Git checkout", "build dirt": "local changes",
                           "build ref": "stale", "build output": "isolated output",
                           "replacement": "reservation was replaced"}[fault]
                self.assert_unadmitted(message, shell, number=number)
                self.assertEqual(bool(setup), not fault.startswith("copy"))

    def test_existing_paths_are_preserved(self):
        self.copies.mkdir()
        sentinel = self.scratch / "sentinel"
        sentinel.mkdir()
        (sentinel / "draft").write_bytes(b"keep")
        self.target.symlink_to(sentinel, target_is_directory=True)
        self.assert_unadmitted("physical directory")
        self.assertEqual(self.target.readlink(), sentinel)
        self.assertEqual((sentinel / "draft").read_bytes(), b"keep")
        self.target.unlink()
        self.target.symlink_to(sentinel / "missing")
        self.assert_unadmitted("physical directory")
        self.assertEqual(self.target.readlink(), sentinel / "missing")
        self.target.unlink()
        self.target.write_bytes(b"file draft")
        self.assert_unadmitted("physical directory")
        self.assertEqual(self.target.read_bytes(), b"file draft")
        self.target.unlink()
        fixture_git(self.root, "clone", "-q", "--no-local", str(self.root), str(self.target))
        fixture_git(self.target, "checkout", "-qb", f"slice/{SNAPSHOT_NAME}")
        draft = self.target / "draft"
        draft.write_bytes(b"checkout draft")
        self.assert_unadmitted("no regular slice marker")
        self.marker.parent.mkdir(parents=True)
        for data in ("{", json.dumps(dict(SNAPSHOT_PIECE, base=self.head, id="different")),
                     json.dumps(dict(SNAPSHOT_PIECE, base=self.head[:12])),
                     json.dumps(dict(SNAPSHOT_PIECE, base=self.new))):
            self.marker.write_text(data)
            with patch.object(completion.subprocess, "run", snapshot_shell), self.assertRaises(RuntimeError):
                completion.run_slice(SNAPSHOT_PIECE, 1)
            self.assertEqual(self.marker.read_text(), data)
            self.assertEqual(draft.read_bytes(), b"checkout draft")
            self.agent.assert_not_called()
        self.advance_main()
        with self.assertRaisesRegex(RuntimeError, "ancestor of HEAD"):
            completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)
        self.marker.unlink()
        self.marker.symlink_to(sentinel / "draft")
        with self.assertRaisesRegex(RuntimeError, "no regular slice marker"):
            completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)
        self.assertEqual((sentinel / "draft").read_bytes(), b"keep")
        with patch.object(completion, "COPIES", self.root / "nested"):
            with self.assertRaisesRegex(RuntimeError, "overlaps"):
                completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)
        alias = self.scratch / "root-alias"
        alias.symlink_to(self.root, target_is_directory=True)
        with patch.object(completion, "COPIES", alias):
            with self.assertRaisesRegex(RuntimeError, "overlaps"):
                completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)

    def test_copied_completion_and_session_state_do_not_grant_resume(self):
        inherited = self.root / ".raven/completion/slice.json"
        inherited.write_text(json.dumps(dict(SNAPSHOT_PIECE, base=self.head)))
        sessions = self.root / ".riela/sessions"
        sessions.mkdir(parents=True)
        (sessions / "session").write_bytes(b"source session")
        vendor = self.root / "vendor"
        (vendor / "fixture").mkdir(parents=True)
        (vendor / "fixture/.raven").symlink_to(self.root / ".raven", target_is_directory=True)
        copying = self.process("pause copy")
        self.assertEqual(next_event(copying), ("copied old item",))
        contender = self.process("copy")
        self.assertEqual(next_event(contender), ("contended",))
        copying.send("continue")
        self.assertEqual(next_event(copying), ("build",))
        refused = next_event(contender)
        self.assertEqual(refused[0], "refused")
        self.assertIn("no regular slice marker", refused[1])
        self.assertFalse(os.path.lexists(self.marker))
        self.assertFalse((self.target / ".riela/sessions").exists())
        self.assertFalse(os.path.lexists(self.target / "vendor/fixture/.raven"))
        copying.send("continue")
        self.assertEqual(next_event(copying), ("copied", str(self.target)))
        self.assert_snapshot(self.target, self.head)
        self.assertTrue(inherited.is_file())
        self.assertEqual((sessions / "session").read_bytes(), b"source session")

    def test_staged_copy_failure_never_publishes_inherited_marker(self):
        inherited = self.root / ".raven/completion/slice.json"
        inherited.write_text(json.dumps(dict(SNAPSHOT_PIECE, base=self.head)))

        def shell(command, **kwargs):
            if command[0] == "cp":
                RUN(command, **kwargs)
                self.assertTrue((Path(command[-1]) / ".raven/completion/slice.json").is_file())
                raise subprocess.CalledProcessError(1, command)
            return snapshot_shell(command, **kwargs)

        self.assert_unadmitted("snapshot preparation failed", shell)
        self.assertTrue(inherited.is_file())
        with self.assertRaisesRegex(RuntimeError, "independent Git checkout"):
            completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)

    def test_cleanup_leaves_symlinked_parents_alone(self):
        elsewhere = self.scratch / "elsewhere"
        (elsewhere / "sessions").mkdir(parents=True)
        (elsewhere / "package").mkdir()
        (elsewhere / "package/.raven").symlink_to(self.root / ".raven", target_is_directory=True)
        saved = elsewhere / "sessions/draft"
        saved.write_bytes(b"preserve")
        (self.root / ".riela").symlink_to(elsewhere, target_is_directory=True)
        self.assert_unadmitted("physical directory")
        self.assertEqual(saved.read_bytes(), b"preserve")
        (self.root / ".riela").unlink()
        (self.root / "vendor").symlink_to(elsewhere, target_is_directory=True)
        fixture_git(self.root, "add", "vendor")
        fixture_git(self.root, "commit", "-qm", "vendor symlink")
        self.assert_unadmitted("physical directory", number=2)
        self.assertEqual((elsewhere / "package/.raven").readlink(), self.root / ".raven")

    def test_resume_preserves_dirty_draft_commit_and_isolated_output_link(self):
        raven = self.copies / "builds" / SNAPSHOT_NAME
        def setup(command, target):
            if command == ["mise", "run", "build:cli"]:
                raven.mkdir(parents=True)
                (target / ".raven").rmdir()
                (target / ".raven").symlink_to(raven, target_is_directory=True)

        with patch.object(completion.subprocess, "run", lambda cmd, **kw: snapshot_shell(cmd, setup=setup, **kw)):
            completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)
        self.assert_snapshot(self.target, self.head)
        fixture_git(self.target, "commit", "-q", "--allow-empty", "-m", "slice draft commit")
        draft_head = fixture_git(self.target, "rev-parse", "HEAD")
        (self.target / "item").write_bytes(b"dirty draft")
        session = self.marker.with_name("workflow.session.json")
        session.write_bytes(b"preserved session")
        before = self.marker.stat()
        contents = self.marker.read_bytes()
        self.advance_main()

        def forbid_setup(command, **kwargs):
            self.assertTrue(command[0] == "git" or
                            command == [str(self.root / "bin/raven"), "builds", "path"])
            return snapshot_shell(command, **kwargs)

        with patch.object(completion.subprocess, "run", forbid_setup):
            self.assertEqual(completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE), self.target)
        self.assertEqual(fixture_git(self.target, "rev-parse", "HEAD"), draft_head)
        self.assertEqual(self.clean(self.target), "M item")
        self.assertEqual((self.target / "item").read_bytes(), b"dirty draft")
        self.assertEqual(session.read_bytes(), b"preserved session")
        self.assertEqual(self.marker.read_bytes(), contents)
        self.assertEqual(self.marker.stat().st_mtime_ns, before.st_mtime_ns)
        self.assertEqual(self.marker.stat().st_ino, before.st_ino)
        alias = self.copies / "builds/other-slice"
        raven.rename(alias)
        (self.target / ".raven").unlink()
        (self.target / ".raven").symlink_to(alias, target_is_directory=True)
        with patch.object(completion.subprocess, "run", forbid_setup):
            with self.assertRaisesRegex(RuntimeError, "does not point to this checkout"):
                completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)
        self.assertEqual(self.marker.read_bytes(), contents)

    def test_real_read_only_lookup_and_managed_snapshot(self):
        exe = self.root / "bin/raven"
        shutil.copy2(runner.ROOT / "bin/raven", exe)
        source_output = self.scratch / "source output"
        (self.root / ".raven").rename(source_output)
        (self.root / ".raven").symlink_to(source_output)
        (source_output / "_apalache-out").mkdir()
        (self.root / "_apalache-out").symlink_to(source_output / "_apalache-out")
        inherited = source_output / "completion/slice.json"
        inherited.write_text("source marker")
        external = self.scratch / "other output"
        external.mkdir()
        sentinel = external / "keep"
        sentinel.write_text("external sentinel")
        configured_root = self.scratch / "private builds"
        lookup = [str(exe), "builds", "path"]
        observed, setup = [], []

        def shell(command, **kwargs):
            if command == lookup:
                self.assertEqual(kwargs["cwd"], self.target)
                before = [os.path.lexists(self.target / name) for name in (".raven", "_apalache-out")]
                done = RUN(command, **kwargs)
                self.assertEqual(done.returncode, 0, done.stderr)
                destination = Path(done.stdout.removesuffix("\n"))
                self.assertTrue(destination.is_relative_to(configured_root))
                if not observed:
                    self.assertEqual(before, [False, False])
                    self.assertFalse(os.path.lexists(destination))
                    self.assertFalse(configured_root.exists())
                self.assertEqual(before, [os.path.lexists(self.target / name)
                                          for name in (".raven", "_apalache-out")])
                observed.append(destination)
                return done
            if command[0] == "mise":
                self.assertEqual(kwargs["cwd"], self.target)
                self.assertFalse(os.path.lexists(self.marker))
                self.assertFalse(os.path.lexists(observed[0]))
                setup.append(command)
                if command == ["mise", "run", "build:cli"]:
                    RUN([str(exe), "builds", "prepare"], cwd=self.target, check=True, capture_output=True)
                return subprocess.CompletedProcess(command, 0)
            self.assertIn(command[0], ("git", "cp"))
            return RUN(command, **kwargs)

        with patch.dict(os.environ, {"RAVEN_BUILD_ROOT": str(configured_root)}), \
                patch.object(completion.subprocess, "run", shell):
            self.assertEqual(completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE), self.target)
            self.assert_snapshot(self.target, self.head)
            self.assertTrue((self.target / ".raven").samefile(observed[0]))
            self.assertTrue((self.target / "_apalache-out").samefile(observed[0] / "_apalache-out"))
            self.assertFalse(self.marker.samefile(inherited))
            before = self.marker.stat()
            content = self.marker.read_bytes()
            self.assertEqual(completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE), self.target)
            self.assertEqual(self.marker.read_bytes(), content)
            self.assertEqual(self.marker.stat().st_ino, before.st_ino)
            self.assertEqual(self.marker.stat().st_mtime_ns, before.st_mtime_ns)
            (self.target / ".raven").unlink()
            (self.target / ".raven").symlink_to(external)
            with self.assertRaisesRegex(RuntimeError, "does not point to this checkout"):
                completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE)
        self.assertEqual(setup, [["mise", "trust"], ["mise", "run", "build:cli"]])
        self.assertTrue(all(path == observed[0] for path in observed))
        self.assertEqual(len(observed), 3)
        self.assertEqual(inherited.read_text(), "source marker")
        self.assertEqual(sentinel.read_text(), "external sentinel")
        self.agent.assert_not_called()

    def test_invalid_native_resolver_never_admits_a_snapshot(self):
        exe = self.root / "bin/raven"
        link = self.scratch / "dangling destination"
        link.symlink_to(self.scratch / "missing")
        for number, (reply, status, message) in enumerate([
            (None, 0, "Raven CLI is missing"),
            (str(self.scratch / "plausible"), 23, "exited 23: resolver refused"),
            ("relative", 0, "invalid path"),
            (str(link), 0, "not a physical build destination"),
        ], 1):
            with self.subTest(message=message):
                exe.unlink(missing_ok=True)
                if reply is not None:
                    exe.write_text("#!/bin/sh\nexit 99\n")
                    exe.chmod(0o700)

                def shell(command, **kwargs):
                    if command == [str(exe), "builds", "path"]:
                        self.assertEqual(kwargs["cwd"], self.copies / f"r{number}-snapshot")
                        return subprocess.CompletedProcess(command, status, reply + "\n", "resolver refused")
                    self.assertIn(command[0], ("git", "cp"))
                    return RUN(command, **kwargs)

                self.assert_unadmitted(message, shell, number=number)
        self.assertTrue(link.is_symlink())

    def test_failed_setup_does_not_publish_marker(self):
        def setup(command, target):
            if command == ["mise", "run", "build:cli"]:
                self.assertFalse((target / ".raven/completion/slice.json").exists())
                raise subprocess.CalledProcessError(18, command)

        self.assert_unadmitted("non-zero exit status 18",
                               lambda command, **kw: snapshot_shell(command, setup=setup, **kw))

    def test_reservation_refuses_second_copy_at_build_barrier(self):
        copying = self.process("pause copy")
        self.assertEqual(next_event(copying), ("copied old item",))
        copying.send("continue")
        self.assertEqual(next_event(copying), ("build",))
        identity = self.target.stat()
        contender = self.process("pause copy")
        refused = next_event(contender)
        self.assertEqual(refused[0], "refused")
        self.assertIn("no regular slice marker", refused[1])
        self.assertTrue(os.path.samestat(self.target.stat(), identity))
        self.assertFalse(os.path.lexists(self.marker))
        copying.send("continue")
        self.assertEqual(next_event(copying), ("copied", str(self.target)))
        self.assert_snapshot(self.target, self.head)
        published = self.marker.stat()
        with patch.object(completion.subprocess, "run", snapshot_shell):
            self.assertEqual(completion.copy_checkout(SNAPSHOT_NAME, SNAPSHOT_PIECE), self.target)
        self.assertTrue(os.path.samestat(self.marker.stat(), published))
        self.assertEqual(self.marker.stat().st_mtime_ns, published.st_mtime_ns)

    def test_setup_cannot_attach_occupied_completion_output(self):
        old = self.copies / "builds" / SNAPSHOT_NAME / "completion/slice.json"
        old.parent.mkdir(parents=True)
        old.write_bytes(b"prior completion state")
        self.assert_unadmitted("occupied")
        self.assertEqual(old.read_bytes(), b"prior completion state")

    def test_run_slice_admits_snapshot_and_fetches_unaccepted_work(self):
        def agent(workflow, target, _):
            self.assertEqual(workflow, "noko-completion-slice")
            self.assert_snapshot(target, self.head)
            fixture_git(target, "commit", "-q", "--allow-empty", "-m", "unaccepted work")
            return False

        self.agent.side_effect = agent
        with patch.object(completion.subprocess, "run", snapshot_shell):
            outcome = completion.run_slice(SNAPSHOT_PIECE, 1)
            self.assertEqual(completion.run_slice(SNAPSHOT_PIECE, 1), outcome)
        self.agent.assert_called_once()
        self.assertFalse(outcome["accepted"])
        self.assertEqual(fixture_git(self.root, "rev-parse", "HEAD"), self.head)
        self.assertEqual(fixture_git(self.root, "rev-parse", f"refs/noko-slices/{SNAPSHOT_NAME}"), outcome["commit"])
