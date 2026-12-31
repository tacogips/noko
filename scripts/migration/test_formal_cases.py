"""Offline regression gate for formal.execute_case with in-process fake engines."""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
import fcntl
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import local_quint
import local_quint_fallback as fallback
import local_quint_native as native
from migration import formal
import formal_toolhash as toolhash


class FormalCases(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir=os.environ.get("RAVEN_RUN_DIR"))
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.slots = self.root / "slots"
        self.binary = self.root / "raven"
        self.quint = self.root / "quint"
        self.binary.write_bytes(b"fake Raven")
        self.quint.write_bytes(b"fake Quint")
        self.quint.chmod(0o700)
        self.source = self.root / "model.qnt"
        self.source.write_text('module model { import dep.* from "./dep" }\n')
        self.dep = self.root / "dep.qnt"
        self.dep.write_text("module dep { pure val choice = 1 }\n")
        private = {
            "HOME": str(self.root), "PATH": str(self.root), "RAVEN_RUN_DIR": str(self.root),
            "NOKO_FORMAL_CACHE": str(self.root / "authority"), "NOKO_CHECK_SLOTS": str(self.slots),
        }
        for patch in (mock.patch.dict(os.environ, private, clear=True),
                      mock.patch.object(formal, "selected_raven", return_value=(self.binary, formal.ROOT)),
                      mock.patch.object(formal, "selected_revision", return_value="fake approved pin")):
            patch.start()
            self.addCleanup(patch.stop)
        self.calls = []
        self.count = 0
        self.ready = True
        self.response = (0, False, "holds safe: veil, 2 states\n", "engine veil: automatic\n")
        self.search = None

    def runner(self, argv, cwd, stdout, stderr, seconds, env):
        self.calls.append((list(argv), cwd, seconds))
        self.assertTrue(cwd.is_relative_to(self.root))
        self.assertFalse(stdout.exists() or stderr.exists())
        command = tuple(argv[1:3])
        if command == ("veil", "install"):
            response = (0, False, "ready: fake Veil\n" if self.ready else "missing engine\n", "")
        elif command == ("quint", "check"):
            response = (0, False, "checked\n", "")
        elif self.search:
            response = self.search(argv, cwd, env)
        else:
            response = self.response
        code, timed_out, out, err = response
        with stdout.open("x") as stream:
            stream.write(out)
        with stderr.open("x") as stream:
            stream.write(err)
        return dict(exit=code, signal=-code if code < 0 else None, timeout=timed_out, launch_error=None,
                    cancelled=None, cleanup="complete", pgid=123, started=10, ended=11,
                    stdout=str(stdout), stderr=str(stderr))

    def case(self, *, step="obligation", instant=False, purpose="suite", reservation=None, control=False):
        self.count += 1
        work = self.root / f"work-{self.count}"
        output = work / "evidence"
        output.mkdir(parents=True)
        source = self.source
        logical = "model.qnt"
        invariant, depth, init, expect, suite = "safe", 0, "init", "safe", "fixture"
        artifact, variables = None, ()
        if control:
            source = work / "weak.qnt"
            self.source.write_text("module model { pure val framed = true" + native.WEAK_FACT + " }\n")
            source.write_text(self.source.read_text().replace(native.WEAK_FACT, ""))
            logical = "weak.qnt"
            invariant, depth, init, expect, suite = "inductive", 1, "anywhere", "reachable", "search-index"
            artifact = output / "induction-control.itf.json"
            variables = ("cur", "prev", "inp", "status")
        staged = native.stage(source, self.source, work / "stage", self.root, "model", init, "step", depth)
        binary = str(self.binary)
        common = ("--main", "bounded", "--init", "bounded_init", "--step", "bounded_step")
        argv = ((binary, "quint", "refute", str(staged.harness), invariant, *common,
                 "--seed", "42", "--sim-samples", "20000", "--sim-steps", "1") if control else
                (binary, "quint", "verify", str(staged.harness), *common, "--invariant", invariant))
        preflight = ((binary, "veil", "install", "--check"), (binary, "quint", "check", str(staged.source)),
                     (binary, "quint", "check", str(staged.harness)))
        case = native.Case(suite, step, invariant, depth, expect, init, "step", staged, logical, variables, argv,
                           () if instant else preflight, self.runner, artifact=artifact,
                           purpose=purpose, reservation=reservation)
        return case, work, output

    def execute(self, fixture):
        case, work, output = fixture
        published = []
        row, refs = formal.execute_case(case, work_root=work, evidence=output, on_attempt=published.append)
        for attempt in published:
            self.assertTrue(Path(attempt["attemptReference"]["manifest"]["path"]).is_file())
            self.assertTrue(Path(attempt["publishedLog"]).is_file())
        return row, published, refs

    def legacy_fingerprint(self, *args, **kwargs):
        _, execution = self.original_fingerprint(*args, **kwargs)
        manifest = toolhash.read_manifest(formal.store_path(), execution["tools"]["evaluator"])
        execution["tools"]["evaluator"] = {
            path: {"resolved": resolved, "sha256": sha} for path, (resolved, sha) in manifest["files"].items()
        }
        execution["version"] = 2
        del execution["distributions"]
        return formal.evidence.key(execution), execution

    def test_bounded_public_path_shares_one_tool_content_walk(self):
        veil = self.root / ".cache/raven/veil"
        tool = veil / "veil/engine/Glue.olean"
        tool.parent.mkdir(parents=True)
        tool.write_text("first")
        (tool.parent / ".quint-built").write_text("ready")
        with mock.patch.object(toolhash, "local_filesystem", return_value=True), \
             mock.patch.object(toolhash, "clock", lambda:
                               (time.time_ns() + 10 * toolhash.CLOCK_MARGIN, time.monotonic_ns())), \
             mock.patch.object(toolhash, "hash_file", wraps=toolhash.hash_file) as read:
            first, _, _ = self.execute(self.case())
            self.assertTrue(first["accepted"], first["verdict"])
            self.assertEqual(sum(call.args[0] == tool for call in read.call_args_list), 1)
            warm, _, _ = self.execute(self.case())
            self.assertTrue(warm["reuse"])
            self.assertEqual(read.call_count, 2)
            views = first["inputs"]["execution"]["distributions"]["veil"]
            self.assertEqual(set(views), {"search", "bounded"})
            manifest = toolhash.read_manifest(formal.store_path(), views["bounded"])
            self.assertIn(str(tool), manifest["files"])
            tool.write_text("other")
            changed, _, _ = self.execute(self.case())
            self.assertTrue(changed["accepted"])
            self.assertNotEqual(changed["key"], first["key"])
            self.assertEqual(read.call_count, 3)
        self.assertEqual(len(self.calls), 8)

    def test_preflight_failure_is_published_without_search_or_fallback(self):
        self.ready = False
        row, attempts, refs = self.execute(self.case())
        self.assertFalse(row["accepted"])
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(len(attempts), 1)
        self.assertEqual(len(refs), 1)
        self.assertEqual(row["preflight"][0]["exit"], 0)
        self.assertFalse(row["searchStarted"])
        self.assertIn("missing engine", Path(row["preflight"][0]["logPath"]).read_text())

    def test_duplicate_callers_rejudge_one_origin_and_engine_changes_invalidate_it(self):
        left, right = self.case(), self.case()
        with ThreadPoolExecutor(max_workers=2) as executor:
            a, b = executor.map(self.execute, (left, right))
        self.assertEqual(len(self.calls), 4)
        self.assertEqual(a[0]["key"], b[0]["key"])
        self.assertEqual(a[2], b[2])
        self.assertEqual({a[0]["reuse"], b[0]["reuse"]}, {True, False})
        self.assertEqual(len(a[0]["preflight"]), 3)
        self.assertEqual(a[0]["started"], 10)
        self.quint.write_bytes(b"changed Quint")
        current, _, _ = self.execute(self.case())
        self.assertNotEqual(current["key"], a[0]["key"])
        self.assertTrue(current["accepted"])
        self.assertEqual(len(self.calls), 8)

    def test_missing_origin_stream_invalidates_a_pass(self):
        first, _, _ = self.execute(self.case(instant=True))
        Path(first["stderr"]).unlink()
        current, attempts, _ = self.execute(self.case(instant=True))
        self.assertFalse(attempts[0]["logComplete"])
        self.assertFalse(attempts[0]["accepted"])
        self.assertTrue(current["accepted"])
        self.assertFalse(current["reuse"])
        self.assertEqual(len(self.calls), 2)

    def test_timeout_survives_label_freshness_and_deleted_stream(self):
        self.response = (-15, True, "", "engine veil searching\n")
        self.original_fingerprint = formal.fingerprint
        with mock.patch.object(formal, "fingerprint", self.legacy_fingerprint):
            first, _, _ = self.execute(self.case(instant=True))
        self.assertEqual(first["result"], "no verdict")
        self.assertEqual(first["signal"], 15)
        Path(first["logPath"]).unlink()
        with mock.patch.dict(os.environ, {"RAVEN_VERIFY_FRESH": "1"}):
            current, _, _ = self.execute(self.case(step="new-label", instant=True))
        self.assertFalse(current["accepted"])
        self.assertFalse(current["logComplete"])
        self.assertEqual(len(self.calls), 1)

    def test_inherited_kill_waits_for_exclusive_standalone_retry(self):
        self.response = (-9, False, "", "engine veil\n")
        with mock.patch.dict(os.environ, {"NOKO_CHECK_IN_SLOT": "1"}), \
             mock.patch.object(formal.checks, "take_slot", side_effect=AssertionError("nested slot")):
            first, _, _ = self.execute(self.case(instant=True))
        self.assertEqual(first["result"], "killed")
        original = self.runner

        def isolated(*args):
            with (self.slots / "heavy.lock").open("a") as observer:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(observer, fcntl.LOCK_SH | fcntl.LOCK_NB)
            return original(*args)

        self.runner = isolated
        row, attempts, _ = self.execute(self.case(instant=True))
        self.assertTrue(row["retry"])
        self.assertEqual([item["exit"] for item in attempts], [-9, -9])
        self.execute(self.case(instant=True))
        self.assertEqual(len(self.calls), 2)

    def test_reserved_slot_uses_no_nested_budget(self):
        with native.pair_reservations(formal.checks) as (first, _):
            with mock.patch.object(formal.checks, "take_slot", side_effect=AssertionError("nested slot")):
                case = self.case(instant=True, purpose="overlap-fixture", reservation=first)
                row, _, _ = self.execute(case)
        self.assertTrue(row["accepted"])
        self.assertFalse(row["reuse"])
        self.assertEqual(len(self.calls), 1)

    def test_native_control_is_rejudged_and_restored_exclusively(self):
        initial = {"head": {"exists": True, "gen": 10**40}, "sh": {"on": True, "gen": 10**40}}
        states = [{"cur": initial, "prev": initial, "inp": {"op": op}, "status": "Ok", "bounded_used": n}
                  for n, op in enumerate(("init", "publish"))]
        transcript = "".join(f"[State {n}]\n{json.dumps(state)}\n" for n, state in enumerate(states))
        self.response = (0, False, transcript + "violated inductive: veil, 2 states\n", "engine veil\n")
        cold = self.case(control=True, instant=True)
        first, _, _ = self.execute(cold)
        self.assertTrue(first["accepted"])
        warm = self.case(control=True, instant=True)
        row, _, _ = self.execute(warm)
        self.assertTrue(row["reuse"])
        self.assertEqual(cold[0].artifact.read_bytes(), warm[0].artifact.read_bytes())
        occupied = self.case(control=True, instant=True)
        occupied[0].artifact.write_bytes(b"owned by caller")
        row, _, _ = self.execute(occupied)
        self.assertFalse(row["accepted"])
        self.assertEqual(occupied[0].artifact.read_bytes(), b"owned by caller")
        Path(first["artifacts"][cold[0].artifact.name]).write_bytes(b"corrupt")
        recovered, _, _ = self.execute(self.case(control=True, instant=True))
        self.assertTrue(recovered["accepted"])
        self.assertFalse(recovered["reuse"])
        self.assertEqual(len(self.calls), 2)

    def test_rust_control_uses_exit_one_and_rejudges_the_raw_artifact(self):
        self.response = (0, False, '[State 0] {"bounded_used": 0}\n'
                         '[State 1] {"bounded_used": 1}\n'
                         'violated inductive: veil, 2 states\n', "engine veil\n")
        fixture = self.case(control=True, step="quint-induction-control", instant=True)
        parent, _, _ = self.execute(fixture)
        self.assertEqual(parent["result"], "artifact needed")
        initial = {"head": {"exists": True, "gen": 10**40}, "sh": {"on": True, "gen": 10**40}}
        states = [{"cur": initial, "prev": initial, "inp": {"op": op}, "status": "Ok", "bounded_used": n}
                  for n, op in enumerate(("init", "publish"))]

        def rust(argv, cwd, _env):
            target = Path(argv[argv.index("--out-itf") + 1])
            self.assertEqual(target.parent, cwd)
            target.write_text(json.dumps({"vars": ["cur", "prev", "inp", "status", "bounded_used"],
                                          "states": native.itf_value(states)}))
            return (1, False, "[violation] Found an issue (100ms).\n  ❌ inductive\n[State 0] {}\n",
                    "error: found a counterexample\n")

        def continuation(fixture):
            case, work, output = fixture
            command = (str(self.quint), "run", str(case.staged.harness), "--main", "bounded", "--init",
                       "bounded_init", "--step", "bounded_step", "--backend", "rust", "--invariant",
                       "inductive", "--seed", "42", "--max-steps", "1", "--max-samples", "20000",
                       "--out-itf", str(case.artifact))
            return replace(case, argv=command, purpose="control-artifact",
                           parent_attempt={key: parent[key] for key in ("key", "logHash")}), work, output

        self.search = rust
        first, attempts, _ = self.execute(continuation(fixture))
        self.assertTrue(first["accepted"])
        self.assertEqual(first["exit"], 1)
        self.assertEqual([a["attempt"] for a in attempts], [2])
        warm = self.case(control=True, step="quint-induction-control", instant=True)
        reused, _, _ = self.execute(continuation(warm))
        self.assertTrue(reused["reuse"])
        self.assertEqual(fixture[0].artifact.read_bytes(), warm[0].artifact.read_bytes())
        self.assertEqual(len(self.calls), 2)

    def test_interrupted_intent_blocks_reentry_with_unknown_outcome(self):
        first, _, refs = self.execute(self.case(instant=True))
        self.assertTrue(first["accepted"])
        Path(refs[0]["manifest"]["path"]).unlink()
        row, attempts, _ = self.execute(self.case(instant=True))
        self.assertFalse(row["accepted"])
        self.assertIn("interrupted with unknown outcome", row["verdict"])
        self.assertEqual(len(attempts), 1)
        self.assertEqual(len(self.calls), 1)

    def fallback_fixture(self, fixture, native_row, port):
        case, work, output = fixture
        dist = self.root / "apalache-dist-fixture"
        jdk = self.root / "jdk"
        if not dist.exists():
            dist.mkdir()
            (dist / "package").write_bytes(b"distribution")
            (jdk / "bin").mkdir(parents=True)
            (jdk / "bin/java").write_bytes(b"offline fixture")
            (jdk / "bin/java").chmod(0o700)
            (jdk / "release").write_text('JAVA_VERSION="21.0.13"\n')
        installation = dict(distribution=dist.name, distribution_sha256=fallback.tree_digest(dist),
                            jdk=fallback.JDK_PIN, jdk_sha256=fallback.tree_digest(jdk))
        reason = "Native fixture exhausted its search."
        auth = dict(suite=case.suite, step=case.step, invariant=case.invariant, init=case.init,
                    action=case.action, depth=case.depth, expect=case.expect, source=case.logical_source,
                    original=case.inputs()["original"], model=native.sha(case.staged.source),
                    native_key=native_row["key"], native_log_sha256=native_row["logHash"],
                    seconds=180, reason=reason, installation=installation)
        auth_path = self.root / "authorization.json"
        auth_path.write_text(json.dumps({case.suite: {case.step: auth}}))
        os.environ.update(NOKO_FALLBACK_AUTHORIZATION=str(auth_path), NOKO_APALACHE_DIST=str(dist),
                          NOKO_FALLBACK_JDK=str(jdk))
        args = local_quint.build_argv(self.source, case.invariant, case.depth, port)
        child = native.fallback_case(
            case, argv=(str(self.quint), *args[1:]), reason=reason, endpoint=f"127.0.0.1:{port}",
            parent_attempt={"key": native_row["key"], "logHash": native_row["logHash"]},
            installation=installation, check_installation=lambda: fallback.installation(auth, os.environ),
            prepare_env=lambda cwd: fallback.stage_environment(cwd, dist, jdk, installation, os.environ))
        return child, work, output

    def test_fallback_bind_budget_and_original_endpoint_rejudgement(self):
        self.response = (3, False, "", "engine veil: search exhausted\n")
        fixture = self.case(instant=True)
        evaluator = self.root / ".quint/rust-evaluator-fixture/bin/evaluator"
        evaluator.parent.mkdir(parents=True)
        evaluator.write_text("fixture evaluator")
        self.original_fingerprint = formal.fingerprint
        with mock.patch.object(formal, "fingerprint", self.legacy_fingerprint):
            parent, _, _ = self.execute(fixture)
        self.assertEqual(parent["result"], "no verdict")

        def bind_then_hold(argv, cwd, env):
            endpoint = argv[argv.index("--server-endpoint") + 1]
            self.assertTrue(Path(env["QUINT_HOME"]).is_relative_to(cwd))
            if endpoint.endswith(":4321"):
                return 1, False, "", "java.net.BindException: Address already in use\n"
            (cwd / "_apalache-out").mkdir()
            (cwd / "_apalache-out" / "report").write_text("checked by fixture\n")
            return (0, False, f"Launching local Apalache server on {endpoint}\nApalache child pid 5432\n"
                    "[ok] No violation found (100ms).\n", "")

        self.search = bind_then_hold
        first, attempts, _ = self.execute(self.fallback_fixture(fixture, parent, 4321))
        self.assertEqual(first["result"], "bind conflict", first["verdict"])
        self.assertEqual([a["attempt"] for a in attempts], [2])
        self.assertIn("veil", parent["inputs"]["execution"]["tools"])
        self.assertNotIn("veil", first["inputs"]["execution"]["tools"])
        second, attempts, _ = self.execute(self.fallback_fixture(fixture, parent, 4322))
        self.assertEqual(first["key"], second["key"])
        self.assertTrue(second["accepted"])
        self.assertEqual([a["attempt"] for a in attempts], [3])
        next_fixture = self.case(instant=True)
        reused, _, _ = self.execute(self.fallback_fixture(next_fixture, parent, 4323))
        self.assertTrue(reused["reuse"])
        self.assertEqual(reused["endpoint"], "127.0.0.1:4322")
        self.assertEqual(len(self.calls), 3)
        Path(second["logPath"]).unlink()
        exhausted, _, _ = self.execute(self.fallback_fixture(self.case(instant=True), parent, 4324))
        self.assertFalse(exhausted["accepted"])
        self.assertEqual(len(self.calls), 3)

    def test_missing_bind_stream_cannot_authorize_endpoint_retry(self):
        self.response = (3, False, "", "engine veil: search exhausted\n")
        fixture = self.case(instant=True)
        parent, _, _ = self.execute(fixture)
        self.response = (1, False, "", "java.net.BindException: Address already in use\n")
        first, _, _ = self.execute(self.fallback_fixture(fixture, parent, 4321))
        self.assertEqual(first["result"], "bind conflict", first["verdict"])
        Path(first["stderr"]).unlink()

        retry, _, _ = self.execute(self.fallback_fixture(self.case(instant=True), parent, 4322))
        self.assertFalse(retry["accepted"])
        self.assertFalse(retry["logComplete"])
        self.assertIn("intact bind conflict evidence", retry["verdict"])
        self.assertEqual(len(self.calls), 2)

    def test_public_verify_retries_java_only_on_a_distinct_endpoint(self):
        self.response = (3, False, "", "engine veil: search exhausted\n")

        def verify():
            _, work, output = self.case()
            return local_quint.verify(self.source, "safe", 0, "safe", work, output,
                                      "obligation", suite="fixture")

        with mock.patch.object(local_quint, "CHECKOUT", self.root), \
             mock.patch.object(native, "supervise", self.runner), \
             mock.patch.object(fallback, "supervise", self.runner), \
             mock.patch.object(local_quint, "allocate_endpoint", side_effect=[4321, 4322, 4323]) as allocate:
            with self.assertRaisesRegex(local_quint.LocalQuintError, "no verdict") as failed:
                verify()
            parent, = failed.exception.records
            self.assertEqual(len(self.calls), 4)
            allocate.assert_not_called()
            self.fallback_fixture(self.case(), parent, 4321)

            def search(argv, cwd, env):
                self.assertEqual(argv[:3], [str(self.quint), "verify", str(self.source)])
                endpoint = argv[argv.index("--server-endpoint") + 1]
                self.assertEqual(Path(env["QUINT_HOME"]), cwd / "home/.quint")
                if endpoint == "127.0.0.1:4321":
                    return 1, False, "", "java.net.BindException: Address already in use\n"
                (cwd / "_apalache-out").mkdir()
                (cwd / "_apalache-out" / "report").write_text("checked by fixture\n")
                return (0, False, f"Launching local Apalache server on {endpoint}\nApalache child pid 5432\n"
                        "[ok] No violation found (100ms).\n", "")

            self.search = search
            attempts = verify()
            self.assertEqual([row["result"] for row in attempts], ["no verdict", "bind conflict", "passed"])
            self.assertEqual([row["endpoint"] for row in attempts], [None, "127.0.0.1:4321", "127.0.0.1:4322"])
            self.assertEqual(allocate.call_count, 2)
            for row in attempts[1:]:
                self.assertEqual(row["cleanup"], "complete")
                self.assertFalse((Path(row["cwd"]) / "home").exists())
                self.assertFalse((Path(row["cwd"]) / "tmp").exists())
                self.assertTrue(Path(row["logPath"]).is_file())
            reused = verify()[-1]
            self.assertTrue(reused["reuse"])
            self.assertEqual(reused["endpoint"], "127.0.0.1:4322")
            self.assertEqual(allocate.call_count, 3)
            self.assertEqual(len(self.calls), 6)

    def test_illegal_fallback_with_forged_parent_never_dispatches(self):
        fixture = self.case(instant=True)
        parent = {"key": "a" * 64, "logHash": "b" * 64}
        child, _, _ = self.execute(self.fallback_fixture(fixture, parent, 4321))
        self.assertFalse(child["accepted"])
        self.assertFalse(child["searchStarted"])
        self.assertIn("native continuation receipt", child["verdict"])
        self.assertEqual(self.calls, [])


if __name__ == "__main__":
    unittest.main()
