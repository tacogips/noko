"""Offline cases for the public suite verifier and its bounded verdict contract."""
from dataclasses import replace
import fcntl
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest import mock

import local_quint as lq
import local_quint_fallback as fallback
import local_quint_native as native
from migration import formal, run_checks

ROOT = Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin/retrieval/model.qnt"


class NativeCases(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=os.environ.get("RAVEN_RUN_DIR"))
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.evidence = self.root / "evidence"
        self.evidence.mkdir()
        self.env = mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": str(self.root)})
        self.env.start()
        self.addCleanup(self.env.stop)

    def executor(self, stdout, stderr, status, inspect=None):
        """Only replace the coordinator boundary. Use the real runner and judge."""
        def execute(case, *, work_root, evidence, on_attempt):
            if inspect:
                inspect(case)
            cwd = Path(tempfile.mkdtemp(dir=work_root))
            out, err = cwd / "stdout", cwd / "stderr"
            cmd = [sys.executable, "-B", "-c",
                   "import sys; sys.stdout.write(sys.argv[1]); sys.stderr.write(sys.argv[2]); "
                   "sys.exit(int(sys.argv[3]))", stdout, stderr, str(status)]
            run = case.runner(cmd, cwd, out, err, case.seconds)
            log = evidence / f"{case.step}-attempt1.log"
            log.write_bytes(out.read_bytes() + b"\n" + err.read_bytes())
            row = dict(run, **case.judge(run, cwd), key="fixture",
                       endpoint=case.endpoint, cwd=str(cwd), reuse=False,
                       logPath=str(log), logHash=native.sha(log))
            on_attempt(row)
            return row, [row]

        return execute

    def verify(self, stdout, stderr, status=0, *, expect="safe", inv="safe", inspect=None, **options):
        with mock.patch.object(formal, "selected_raven", return_value=(Path("/offline/raven"), ROOT)), \
             mock.patch.object(formal, "execute_case", self.executor(stdout, stderr, status, inspect), create=True):
            return lq.verify(MODEL, inv, options.pop("depth", 8), expect, self.root, self.evidence,
                             options.pop("step", "fixture"), **options)

    def test_native_holds_without_optional_installations_or_java_builder(self):
        def inspect(case):
            self.assertEqual(case.argv[1:3], ("quint", "verify"))
            self.assertEqual(case.argv[-2:], ("--invariant", "safe"))
            self.assertNotIn("--max-steps", case.argv)
            self.assertEqual(case.seconds, 180)
            self.assertIsNone(case.prepare_env)
            self.assertEqual(case.preflight[0][1:], ("veil", "install", "--check"))
            self.assertEqual(case.preflight[1][3], str(case.staged.source))
            self.assertEqual(case.preflight[2][3], str(case.staged.harness))
            harness = case.staged.harness.read_text()
            self.assertIn('import model.* from "./model"', harness)
            self.assertIn("bounded_used < 0, step", harness)
            self.assertIn("init, bounded_used' = 0", harness)

        builder = mock.Mock(side_effect=AssertionError("native called Java builder"))
        with mock.patch.dict(os.environ, {"NOKO_APALACHE_DIST": "", "NOKO_FALLBACK_JDK": "",
                                         "NOKO_FALLBACK_AUTHORIZATION": ""}):
            rows = self.verify("holds safe: veil, 1 states\n", "engine veil: automatic\n",
                               inspect=inspect, argv_builder=builder, depth=0)
        self.assertEqual([(r["exit"], r["engine"], r["accepted"]) for r in rows], [(0, "veil", True)])
        self.assertIsNone(rows[0]["endpoint"])
        builder.assert_not_called()

    @staticmethod
    def trace(goal="neverReturn", op="search", indices=(0, 1), counters=(0, 1)):
        first = {"inp": {"op": "init"}, "cur": {"shown": []}, "prev": {"shown": []}, "status": "Ok"}
        last = {"inp": {"op": op}, "cur": {"shown": [1]}, "prev": {"shown": []}, "status": "Ok"}
        return "".join(f"[State {i}] {json.dumps(dict(s, bounded_used=n))}\n"
                       for i, n, s in zip(indices, counters, (first, last))) + f"violated {goal}: rust, seed 42\n"

    def test_witness_depth_comes_from_states(self):
        rows = self.verify(self.trace(), "engine rust\n", expect="reachable", inv="neverReturn",
                           inspect=lambda case: self.assertEqual(case.argv[-6:],
                               ("--seed", "42", "--sim-samples", "20000", "--sim-steps", "8")))
        self.assertEqual(rows[0]["witness_depth"], 1)
        self.assertEqual(rows[0]["seed"], 42)

    def test_bad_verdicts_retain_attempts_and_do_not_authorize_fallback(self):
        cases = [
            (self.trace(goal="neverPublish"), "engine rust\n", "property"),
            (self.trace(op="capture"), "engine rust\n", "endpoint"),
            (self.trace().replace('"op": "init"', '"op": "capture"'), "engine rust\n", "initializer"),
            (self.trace(counters=(0, 2)), "engine rust\n", "increment"),
            (self.trace(indices=(0, 2)), "engine rust\n", "unordered"),
            (self.trace().replace("seed 42", "seed 11"), "engine rust\n", "seed"),
            (self.trace(), "engine rust\nengine veil\n", "alongside"),
            (self.trace().rstrip(), "engine rust\n", "truncated"),
            (self.trace() + self.trace(), "engine rust\n", "final"),
            (self.trace(), "engine rust\nerror: partial operator\n", "failure"),
        ]
        for i, (stdout, stderr, reason) in enumerate(cases):
            with self.subTest(reason=reason):
                sink = []
                step = f"failure-{i}"
                with self.assertRaisesRegex(lq.LocalQuintError, reason) as failed:
                    self.verify(stdout, stderr, expect="reachable", inv="neverReturn", step=step, sink=sink)
                self.assertEqual(failed.exception.records, sink)
                self.assertEqual(json.loads((self.evidence / f"{step}.attempts.json").read_text()), sink)
                self.assertFalse(sink[0]["accepted"])

    def test_bound_rejects_depth_plus_one(self):
        first, second, result = self.trace().splitlines()
        third = second.replace("[State 1]", "[State 2]").replace('"bounded_used": 1', '"bounded_used": 2')
        with self.assertRaisesRegex(lq.LocalQuintError, "bound"):
            self.verify("\n".join((first, second, third, result, "")), "engine rust\n",
                        expect="reachable", inv="neverReturn", depth=1)

    def test_staging_hashes_relative_imports_actions_and_stable_reruns(self):
        source = self.root / "collect.qnt"
        dep = self.root / "dep.qnt"
        source.write_text('module collect { import dep.* from "./dep" }\n')
        dep.write_text("module dep { pure val v = 1 }\n")

        def staging(name, init="init"):
            return native.stage(source, source, self.root / name, self.root, "collect", init, "step", 8)

        a, b, other = staging("a"), staging("b"), staging("other", "anywhere")
        self.assertEqual(a.harness.read_bytes(), b.harness.read_bytes())
        case = native.Case("fixture", "step", "safe", 8, "safe", "init", "step", a, "collect.qnt",
                           (), ("quint", "verify", str(a.harness)), (), native.supervise)
        relocated = replace(case, staged=b, argv=("quint", "verify", str(b.harness)))
        self.assertEqual(case.inputs(), relocated.inputs())
        changed = replace(case, staged=other, argv=("quint", "verify", str(other.harness)), init="anywhere")
        self.assertNotEqual(case.inputs(), changed.inputs())
        dep.write_text("module dep { pure val v = 2 }\n")
        with self.assertRaisesRegex(ValueError, "changed"):
            case.inputs()
        newer = staging("newer")
        self.assertNotEqual(newer.files[newer.root / "dep.qnt"], a.files[a.root / "dep.qnt"])

    def test_reserved_name_in_import_rejected(self):
        source = self.root / "model.qnt"
        dep = self.root / "dep.qnt"
        source.write_text('module model { import dep.* from "./dep" }\n')
        dep.write_text("module dep { pure def /* nearby comment */ bounded_step(x) = x }\n")
        with self.assertRaisesRegex(ValueError, "reserved harness name bounded_step"):
            native.stage(source, source, self.root / "copy", self.root, "model", "init", "step", 0)

    def induction_case(self, *, step="quint-induction-control"):
        original = ROOT / "odin/searchindex/model.qnt"
        weak = self.root / "weak.qnt"
        weak.write_bytes(original.read_bytes().replace(native.WEAK_FACT.encode(), b""))
        staged = native.stage(weak, original, self.root / "staged", ROOT, "model", "anywhere", "step", 1)
        return native.Case("search-index", step, "inductive", 1, "reachable", "anywhere", "step",
                           staged, "odin/searchindex/weak.qnt", ("cur", "prev", "inp", "status"),
                           ("raven", "quint", "refute"), (), native.supervise,
                           self.evidence / "induction-control.itf.json")

    def test_induction_control_projects_both_states_with_exact_integers(self):
        case = self.induction_case()
        initial = {"head": {"exists": True, "gen": 10**42}, "sh": {"on": True, "gen": 10**42}}
        states = [{"cur": initial, "prev": initial, "inp": {"op": "init"}, "status": "Ok", "bounded_used": 0},
                  {"cur": initial, "prev": initial, "inp": {"op": "publish"}, "status": "Ok", "bounded_used": 1}]
        native.project_control(states, case.variables, case.artifact)
        trace = json.loads(case.artifact.read_text())
        self.assertEqual(trace["vars"], list(case.variables))
        for actual, source in zip(trace["states"], states):
            self.assertEqual(actual, native.itf_value({k: v for k, v in source.items() if k != "bounded_used"}))
        states[0]["cur"] = dict(initial, sh={"on": True, "gen": 2})
        states[0]["prev"] = states[0]["cur"]
        states[1]["prev"] = states[0]["cur"]
        with self.assertRaisesRegex(ValueError, "weakened frame"):
            native.project_control(states, case.variables, case.artifact.with_suffix(".corrupt"))

    def test_weak_mutation_must_be_exact(self):
        original = ROOT / "odin/searchindex/model.qnt"
        weak = self.root / "weak.qnt"
        weak.write_text(original.read_text().replace(native.WEAK_FACT, "") + "\n")
        with self.assertRaisesRegex(ValueError, "exactly the reviewed"):
            native.stage(weak, original, self.root / "copy", ROOT, "model", "anywhere", "step", 1)

    def test_fallback_authorization_rejects_transferred_attempts_and_corrupt_logs(self):
        case = self.induction_case()
        log = self.evidence / "native.log"
        log.write_text("engine veil: undecided\n")
        row = {"logPath": str(log), "logHash": native.sha(log), "key": "native-key",
               "result": "no verdict", "exit": 3, "cleanup": "complete"}
        seconds, reason = fallback.FALLBACK_LIMITS[case.step]
        entry = dict(suite=case.suite, step=case.step, invariant=case.invariant, depth=case.depth,
                     init=case.init, action=case.action, expect=case.expect, source=case.logical_source,
                     model=native.sha(case.staged.source), original=case.inputs()["original"],
                     native_key=row["key"], native_log_sha256=row["logHash"], seconds=seconds, reason=reason)
        self.assertEqual(fallback.authorization(case, row, entry)[:2], (seconds, reason))
        for bad_case, bad_row, bad_entry in [
            (replace(case, step="quint-induction-step"), row, entry),
            (replace(case, init="init"), row, entry),
            (case, row, dict(entry, reason=" ")),
            (case, dict(row, exit=2), entry),
            (case, dict(row, cleanup="failed"), entry),
            (case, dict(row, accepted=True), entry),
            (case, dict(row, logPath=str(log.with_suffix(".missing"))), entry),
        ]:
            with self.assertRaises(ValueError):
                fallback.authorization(bad_case, bad_row, bad_entry)
        log.unlink()
        with self.assertRaisesRegex(ValueError, "complete native log"):
            fallback.authorization(case, row, entry)

    def test_offline_distribution_and_verified_jdk_stage_only_in_child(self):
        dist = self.root / "apalache-dist-fixture"
        jdk = self.root / "jdk"
        attempt = self.root / "attempt"
        for directory in (dist, jdk / "bin", attempt):
            directory.mkdir(parents=True)
        (dist / "solver.jar").write_bytes(b"distribution bytes")
        (jdk / "release").write_text('JAVA_VERSION="21.0.13.1"\n')
        java = jdk / "bin/java"
        java.write_text("#!/bin/sh\nexit 99\n")
        java.chmod(0o700)
        identities = dict(distribution=dist.name, jdk=fallback.JDK_PIN,
                          distribution_sha256=fallback.tree_digest(dist), jdk_sha256=fallback.tree_digest(jdk))
        env = {"HOME": "/original/home", "QUINT_HOME": "/original/quint", "PATH": "/usr/bin",
               "NOKO_APALACHE_DIST": str(dist), "NOKO_FALLBACK_JDK": str(jdk)}
        before = dict(env)
        self.assertEqual(fallback.installation({"installation": identities}, env), (dist, jdk, identities))
        child = fallback.stage_environment(attempt, dist, jdk, identities, env)
        self.assertEqual(env, before)
        self.assertEqual(child["JAVA_HOME"], str(jdk))
        self.assertEqual(child["PATH"].split(os.pathsep)[0], str(jdk / "bin"))
        self.assertEqual(child["JAVA_TOOL_OPTIONS"], "-Duser.language=en -Duser.country=US")
        self.assertEqual([p.name for p in Path(child["QUINT_HOME"]).iterdir()], [dist.name])
        self.assertEqual(fallback.tree_digest(Path(child["QUINT_HOME"]) / dist.name),
                         identities["distribution_sha256"])
        with self.assertRaises(ValueError):
            fallback.installation({"installation": identities}, dict(env, NOKO_FALLBACK_JDK=""))
        with self.assertRaisesRegex(ValueError, "digests"):
            fallback.installation({"installation": dict(identities, jdk_sha256="wrong")}, env)
        (dist / "escape").symlink_to(java)
        with self.assertRaisesRegex(ValueError, "escaping"):
            fallback.tree_digest(dist)

    def test_native_deadline_preserves_raw_signal_after_owned_cleanup(self):
        process = mock.Mock(pid=4321)
        process.poll.side_effect = [None, -15]
        out = self.root / "stdout"
        err = self.root / "stderr"
        clock = [0.0, 0.0, 180.0, 181.0]
        with mock.patch.object(native.time, "monotonic", side_effect=clock), \
             mock.patch.object(native.subprocess, "Popen", return_value=process) as launch, \
             mock.patch.object(lq, "_wait_group", return_value=False), \
             mock.patch.object(lq, "_end_group") as end:
            row = native.supervise(["fake"], self.root, out, err, 180)
        self.assertTrue(row["timeout"])
        self.assertEqual((row["exit"], row["signal"]), (-15, 15))
        self.assertTrue(out.is_file() and err.is_file())
        launch.assert_called_once()
        end.assert_called_once_with(process)
        process.wait.assert_not_called()

    def test_java_legacy_success_and_bind_retry_are_judged_on_closed_streams(self):
        native_case = self.induction_case()
        case = native.fallback_case(
            native_case, endpoint="127.0.0.1:4321", parent_attempt={"key": "fixture"},
            installation={"jdk": fallback.JDK_PIN}, seconds=300,
            reason=fallback.FALLBACK_LIMITS["quint-induction-control"][1])
        cwd = self.root / "java"
        (cwd / "_apalache-out" / "run").mkdir(parents=True)
        stdout, stderr = cwd / "stdout", cwd / "stderr"
        stdout.write_text("[debug] Launching local Apalache server on 127.0.0.1:4321\n"
                          "[debug] Apalache child pid 4242\n"
                          "[violation] Found an issue (200ms).\n  ❌ inductive\n"
                          "[State 0] {}\n[State 1] {}\n")
        stderr.write_text("error: found a counterexample\n")
        initial = {"head": {"exists": True, "gen": 7}, "sh": {"on": True, "gen": 7}}
        states = [{"cur": initial, "prev": initial, "inp": {"op": op}, "status": "Ok"}
                  for op in ("init", "publish")]
        target = cwd / native_case.artifact.name
        target.write_text(json.dumps({"vars": list(case.variables), "states": native.itf_value(states)}))
        execution = dict(exit=1, launch_error=None, timeout=False, cleanup="complete",
                         stdout=str(stdout), stderr=str(stderr))
        row = case.judge(execution, cwd)
        self.assertTrue(row["accepted"])
        self.assertEqual(row["witness_depth"], 1)
        self.assertEqual(row["artifacts"], {target.name: str(target)})
        target.unlink()
        self.assertFalse(case.judge(execution, cwd)["accepted"])
        stdout.write_text("")
        stderr.write_text("java.net.BindException: Address already in use\n")
        self.assertEqual(case.judge(execution, cwd)["result"], "bind conflict")
        stderr.write_text("java.net.BindException: Address already in use\nConnection refused\n")
        self.assertEqual(case.judge(execution, cwd)["result"], "failed")

    def test_two_slot_reservation_releases_partial_acquisition_on_timeout(self):
        slots = self.root / "slots"
        with mock.patch.dict(os.environ, {"NOKO_CHECK_SLOTS": str(slots), "NOKO_CHECK_IN_SLOT": ""}):
            with run_checks.pool.Control() as control, run_checks.take_slot(control):
                with self.assertRaises(run_checks.pool.Stopped):
                    with native.pair_reservations(run_checks, seconds=0.4):
                        self.fail("pair entered with only one slot")
                # The pair unwound its partial acquisition.
                with (slots / "1.lock").open("a") as released:
                    fcntl.flock(released, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with native.pair_reservations(run_checks) as (first, second):
                self.assertNotEqual(first.name, second.name)
            with mock.patch.dict(os.environ, {"NOKO_CHECK_IN_SLOT": "1"}):
                with self.assertRaisesRegex(ValueError, "outside a single-slot task"):
                    with native.pair_reservations(run_checks):
                        self.fail("pair entered a single-slot task")

    def test_pair_callers_serialize_without_consuming_half_a_pair_each(self):
        slots = self.root / "slots"
        acquired = threading.Event()
        release = threading.Event()
        order = []

        def caller(label):
            with native.pair_reservations(run_checks, seconds=4):
                order.append(label)
                if label == "first":
                    acquired.set()
                    if not release.wait(3):
                        raise RuntimeError("fixture did not release first pair")

        with mock.patch.dict(os.environ, {"NOKO_CHECK_SLOTS": str(slots), "NOKO_CHECK_IN_SLOT": ""}):
            from concurrent.futures import ThreadPoolExecutor
            with ThreadPoolExecutor(max_workers=2) as pool:
                first = pool.submit(caller, "first")
                try:
                    self.assertTrue(acquired.wait(2))
                    second = pool.submit(caller, "second")
                    self.assertEqual(order, ["first"])
                finally:
                    release.set()
                first.result()
                second.result()
            self.assertEqual(order, ["first", "second"])


class FormalCaseHistory(unittest.TestCase):
    """Exercise the coordinator's real locked store with a fake child runner."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=os.environ.get("RAVEN_RUN_DIR"))
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.calls = []
        self.responses = []
        self.binary = self.root / "raven"
        self.binary.write_bytes(b"synthetic Raven identity")
        # All subprocesses in this class are synthetic. Use a private tool
        # identity too, so this unit test never scans the workstation's Veil.
        quint = self.root / "quint"
        quint.write_bytes(b"synthetic Quint identity")
        quint.chmod(0o700)
        settings = mock.patch.dict(os.environ, {
            "HOME": str(self.root), "PATH": str(self.root),
            "RAVEN_RUN_DIR": str(self.root), "NOKO_FORMAL_CACHE": str(self.root / "cache"),
            "NOKO_CHECK_SLOTS": str(self.root / "slots"), "NOKO_CHECK_IN_SLOT": "",
        }, clear=True)
        selected = mock.patch.object(formal, "selected_raven", return_value=(self.binary, ROOT))
        revision = mock.patch.object(formal, "git", return_value="synthetic Raven revision")
        for patch in (settings, selected, revision):
            patch.start()
            self.addCleanup(patch.stop)
        self.source = self.root / "model.qnt"
        self.source.write_text('module model { import dep.* from "./dep" }\n')
        self.dep = self.root / "dep.qnt"
        self.dep.write_text('module dep { pure val x = 1 }\n')
        self.staged_count = 0

    def runner(self, argv, cwd, stdout, stderr, seconds, env=None):
        self.calls.append((list(argv), cwd, seconds))
        code, timeout = self.responses.pop(0)
        Path(stdout).write_text("holds safe: veil, 1 states\n" if code == 0 else "")
        Path(stderr).write_text("engine veil: automatic\n")
        return dict(exit=code, timeout=timeout, signal=-code if code < 0 else None, cleanup="complete",
                    launch_error=None, cancelled=None, pgid=2468, started=1, ended=2,
                    stdout=str(stdout), stderr=str(stderr))

    def execute(self, *, depth=0):
        self.staged_count += 1
        work = self.root / f"execution-{self.staged_count}"
        work.mkdir()
        evidence = work / "evidence"
        evidence.mkdir()
        staged = native.stage(self.source, self.source, work / "stage", self.root,
                              "model", "init", "step", depth)
        argv = (str(self.binary), "quint", "verify", str(staged.harness), "--main", "bounded", "--init",
                "bounded_init", "--step", "bounded_step", "--invariant", "safe")
        case = native.Case("fixture", "history", "safe", depth, "safe", "init", "step", staged, "model.qnt",
                           (), argv, (), self.runner)
        published = []
        row, _ = formal.execute_case(case, work_root=work, evidence=evidence, on_attempt=published.append)
        return row

    def test_timeout_is_not_reentered_across_scratch_names(self):
        self.responses = [(-15, True)]
        first = self.execute()
        second = self.execute()
        self.assertEqual(first["result"], "no verdict")
        self.assertEqual(second["result"], "no verdict")
        self.assertEqual(first["key"], second["key"])
        self.assertEqual(len(self.calls), 1)

    def test_two_kills_exhaust_the_isolated_retry(self):
        self.responses = [(-9, False), (-9, False)]
        first = self.execute()
        second = self.execute()
        self.assertEqual(first["result"], "killed")
        self.assertEqual(second["result"], "killed")
        self.assertEqual(len(self.calls), 2)

    def test_reuse_rejects_missing_logs_and_changed_imports_or_options(self):
        self.responses = [(0, False)] * 4
        first = self.execute()
        second = self.execute()
        self.assertTrue(second["accepted"])
        self.assertTrue(second["reuse"])
        self.assertEqual(first["key"], second["key"])
        Path(first["logPath"]).unlink()
        fresh = self.execute()
        self.assertTrue(fresh["accepted"])
        self.assertFalse(fresh["reuse"])
        self.dep.write_text("module dep { pure val x = 2 }\n")
        changed = self.execute()
        self.assertNotEqual(fresh["key"], changed["key"])
        deeper = self.execute(depth=1)
        self.assertNotEqual(changed["key"], deeper["key"])
        self.assertEqual(len(self.calls), 4)
