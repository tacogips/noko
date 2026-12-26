"""Offline runner and coordinator regressions. Every dispatched task is fake."""
from collections import Counter
import concurrent.futures
from contextlib import ExitStack, redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import re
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


def graph(**tasks):
    return {name: {"depends": list(needs)} for name, needs in tasks.items()}


def row(outcome="passed", code=0):
    return {"outcome": outcome, "exit": code}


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
        self.slot = Mock()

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
            self.assertEqual(report["wallSeconds"], 5)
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
        fake = self.fake(graph(**{"verify:k": (), "test:itf": (), "test:quint": (), "test:release": ()}))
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
        self.assertEqual((legacy_seconds, report["wallSeconds"]), (660.5, 449.5))
        print("Round one: checks 419 -> 289, builds 16 -> 8, simulated seconds 660.5 -> 449.5")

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
            return name.startswith(("test:", "verify:")) and name not in ("verify:packages", "test:release")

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
                        self.assertEqual(fake.events, ["build:x", "resolve paths", "slot", "verify:k"])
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
            self.assertEqual(completion_gate.plan_errors(plan, {"suite": suite}, self.table), [])
            for bad in (dict(suite, runnerExit=1), dict(suite, results={**no_check, "extra": row()}),
                        dict(suite, results=failed_check), dict(suite, all=1), dict(suite, finished=1),
                        dict(suite, failed=None), dict(suite, results=None), dict(suite, dirty=0),
                        dict(suite, runnerExit=False), dict(suite, results={**results, "extra": row("passed", False)}),
                        dict(suite, results={n: r for n, r in results.items() if n != PACKAGES})):
                with self.subTest(bad=bad):
                    self.assertTrue(completion_gate.plan_errors(plan, {"suite": bad}, self.table))
            for key in ("commit", "all", "finished", "dirty", "failed", "runnerExit", "results"):
                self.assertTrue(completion_gate.plan_errors(
                    plan, {"suite": {k: v for k, v in suite.items() if k != key}}, self.table))
            self.dirty = "edited"
            self.assertTrue(completion_gate.plan_errors(plan, {"suite": suite}, self.table))
