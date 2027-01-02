"""Offline regression gate for formal.execute_case with in-process fake engines."""

from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from dataclasses import replace
import fcntl
import json
import os
from pathlib import Path
import shutil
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


RETRIEVAL_USE = "nth in step, replaceAt in advance, nth in advance, replaceAt in clear"
INDEX_ANYWHERE_USE = (
    "nth in framedState, nth in has, nth in advance, replaceAt in advance, nth in bump, "
    "replaceAt in bump, nth in syncVerdict, nth in eligible, nth in readVerdict, nth in doQuery, nth in safe"
)
DEFAULT_VEIL = "raven: engine veil (default): checks every reachable state"
FALLBACK_VEIL = "raven: engine veil (refute fallback): checks every reachable state"
VERIFY_DISPATCH = f"{DEFAULT_VEIL}, and that {RETRIEVAL_USE} have a value\n"
EXIT3_SUFFIX = (
    "raven: no verdict: Quint did not report a verdict (quint verify exit 3)\n"
    "raven: --backend tlc also visits every reachable state (needs Java)\n"
)


def refute_dispatch(depth, uses):
    return (
        f"raven: engine simulator (refute): seed 42, 20000 samples, {depth} steps, 4 threads\n"
        "raven: no violation in 20000 samples, which proves nothing; checking every reachable state with veil\n"
        f"{FALLBACK_VEIL}, and that {uses} have a value\n"
    )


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
        # Keep reviewed origins in the checkout and all staged inputs in private work.
        self.source = formal.ROOT / "odin/retrieval/model.qnt"
        self.index_source = formal.ROOT / "odin/searchindex/model.qnt"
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
        self.response = (0, False, "holds safe: veil, 2 states\n", VERIFY_DISPATCH)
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

    def case(self, *, step=None, instant=False, purpose="suite", reservation=None,
             control=False, reachable=False, depth=0):
        self.count += 1
        work = self.root / f"work-{self.count}"
        output = work / "evidence"
        output.mkdir(parents=True)
        source = original = self.source
        invariant, init, expect, suite = "safe", "init", "safe", "retrieval"
        artifact = None
        if reachable:
            invariant, expect = "neverReturn", "reachable"
        if control:
            source = work / "weak.qnt"
            original = self.index_source
            source.write_bytes(original.read_bytes().replace(native.WEAK_FACT.encode(), b""))
            invariant, depth, init, expect, suite = "inductive", 1, "anywhere", "reachable", "search-index"
            artifact = output / "induction-control.itf.json"
        if step is None:
            step = "quint-induction-control" if control else "obligation"
        logical = original.relative_to(formal.ROOT).with_name(source.name).as_posix()
        staged = native.stage(source, original, work / "stage", formal.ROOT, "model", init, "step", depth)
        variables = native.original_variables(staged.source, "model")
        binary = str(self.binary)
        common = ("--main", "bounded", "--init", "bounded_init", "--step", "bounded_step")
        argv = ((binary, "quint", "refute", str(staged.harness), invariant, *common,
                 "--seed", "42", "--sim-samples", "20000", "--sim-steps", str(depth)) if expect == "reachable" else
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

    def rewrite_origin(self, row, ref):
        manifest = Path(ref["manifest"]["path"])
        formal.evidence.write(manifest, row, replace=True)
        formal.evidence.write(Path(ref["receipt"]), {"manifest": formal.evidence.describe(manifest)}, replace=True)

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

    def test_warm_reuse_reads_no_old_scratch_but_keeps_original_argv_and_preflight(self):
        cold = self.case()
        first, _, _ = self.execute(cold)
        self.assertTrue(first["accepted"], first["verdict"])
        old_stage = cold[0].staged.root
        shutil.rmtree(old_stage)
        shutil.rmtree(first["cwd"])
        warm = self.case()
        self.assertNotEqual(warm[0].staged.root, old_stage)
        cached, _, _ = self.execute(warm)
        self.assertTrue(cached["reuse"])
        self.assertEqual(cached["argv"], list(cold[0].argv))
        self.assertEqual([phase["argv"] for phase in cached["preflight"]],
                         [list(phase) for phase in cold[0].preflight])
        self.assertEqual(len(self.calls), 4)

    def test_warm_reuse_rejects_a_receipted_row_with_wrong_physical_preflight(self):
        first, _, refs = self.execute(self.case())
        original = deepcopy(first)
        for field in ("attempt", "publishedLog", "attemptReference"):
            original.pop(field)
        original["preflight"][1]["argv"][3] = str(self.source)
        self.rewrite_origin(original, refs[0])
        current, _, _ = self.execute(self.case())
        self.assertFalse(current["reuse"])
        self.assertTrue(current["accepted"], current["verdict"])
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
        self.response = (-15, True, "", VERIFY_DISPATCH)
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
        self.response = (-9, False, "", VERIFY_DISPATCH)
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
        initial = f'Rec("head", Rec("exists", true, "gen", {10**40}), "sh", Rec("on", true, "gen", {10**40}))'
        transcript = "".join(f'[State {n}]\ncur = {initial}\nprev = {initial}\n'
                             f'inp = Rec("op", "{op}")\nstatus = "Ok"\nbounded_used = {n}\n'
                             for n, op in enumerate(("init", "publish")))
        self.response = (0, False, transcript + "violated inductive: veil, 2 states\n",
                         refute_dispatch(1, INDEX_ANYWHERE_USE))
        cold = self.case(control=True, instant=True)
        first, _, _ = self.execute(cold)
        self.assertTrue(first["accepted"])
        shutil.rmtree(cold[0].staged.root)
        warm = self.case(control=True, instant=True)
        row, _, _ = self.execute(warm)
        self.assertTrue(row["reuse"])
        self.assertEqual(row["argv"], list(cold[0].argv))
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
        self.response = (0, False, "[State 0]\nbounded_used = 0\n"
                         "[State 1]\nbounded_used = 1\n"
                         "violated inductive: veil, 2 states\n", refute_dispatch(1, INDEX_ANYWHERE_USE))
        fixture = self.case(control=True, step="quint-induction-control", instant=True)
        parent, _, (ref,) = self.execute(fixture)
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
        shutil.rmtree(fixture[0].staged.root)
        rejected = continuation(self.case(control=True, step="quint-induction-control", instant=True))
        original = formal.evidence.read(Path(ref["manifest"]["path"]))
        self.rewrite_origin(dict(original, argv=list(rejected[0].argv)), ref)
        try:
            failed, _, _ = self.execute(rejected)
            self.assertFalse(failed["searchStarted"])
            self.assertFalse(failed["accepted"])
            self.assertEqual(len(self.calls), 1)
        finally:
            self.rewrite_origin(original, ref)
        child_fixture = self.case(control=True, step="quint-induction-control", instant=True)
        child_fixture = (replace(child_fixture[0], artifact=fixture[0].artifact),
                         child_fixture[1], fixture[2])
        first, attempts, _ = self.execute(continuation(child_fixture))
        self.assertTrue(first["accepted"])
        self.assertEqual(first["exit"], 1)
        self.assertEqual([a["attempt"] for a in attempts], [2])
        warm = self.case(control=True, step="quint-induction-control", instant=True)
        reused, _, _ = self.execute(continuation(warm))
        self.assertTrue(reused["reuse"])
        self.assertEqual(child_fixture[0].artifact.read_bytes(), warm[0].artifact.read_bytes())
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
        source = next(iter(case.staged.originals))
        args = local_quint.build_argv(source, case.invariant, case.depth, port)
        child = native.fallback_case(
            case, argv=(str(self.quint), *args[1:]), reason=reason, endpoint=f"127.0.0.1:{port}",
            parent_attempt={"key": native_row["key"], "logHash": native_row["logHash"]},
            installation=installation, check_installation=lambda: fallback.installation(auth, os.environ),
            prepare_env=lambda cwd: fallback.stage_environment(cwd, dist, jdk, installation, os.environ))
        return child, work, output

    def test_fallback_bind_budget_and_original_endpoint_rejudgement(self):
        self.response = (-15, True, "", VERIFY_DISPATCH)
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
        self.response = (-15, True, "", VERIFY_DISPATCH)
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

    def test_refute_timeout_after_the_complete_depth_one_fallback_can_authorize_java(self):
        self.response = (-15, True, "", refute_dispatch(1, RETRIEVAL_USE))
        cold = self.case(reachable=True, depth=1)
        parent, _, _ = self.execute(cold)
        self.assertEqual(parent["result"], "no verdict", parent["verdict"])
        shutil.rmtree(cold[0].staged.root)
        warm = self.case(reachable=True, depth=1)
        self.response = (1, False, "", "java.net.BindException: Address already in use\n")
        first, _, _ = self.execute(self.fallback_fixture(warm, parent, 4321))
        self.assertEqual(first["result"], "bind conflict", first["verdict"])
        self.assertEqual(self.calls[-1][0][:3], [str(self.quint), "verify", str(self.source)])
        self.assertEqual(len(self.calls), 5)

    def test_confirmed_timeout_with_partial_refute_diagnostics_cannot_authorize_java(self):
        wire = refute_dispatch(1, RETRIEVAL_USE).splitlines(keepends=True)
        self.response = (-15, True, "", "".join(wire[:2]))
        cold = self.case(reachable=True, depth=1, instant=True)
        parent, _, _ = self.execute(cold)
        self.assertFalse(parent["accepted"])
        self.assertEqual(parent["result"], "failed")
        self.assertIn("timeout without complete Veil dispatch evidence", parent["verdict"])
        warm = self.case(reachable=True, depth=1, instant=True)
        child, _, _ = self.execute(self.fallback_fixture(warm, parent, 4321))
        self.assertFalse(child["searchStarted"])
        self.assertEqual(len(self.calls), 1)

    def test_exact_exit_three_report_cannot_authorize_java_or_restart_the_parent(self):
        self.response = (3, False, "", VERIFY_DISPATCH + EXIT3_SUFFIX)
        cold = self.case(instant=True)
        parent, _, _ = self.execute(cold)
        self.assertFalse(parent["accepted"])
        self.assertEqual(parent["result"], "no verdict", parent["verdict"])
        self.assertEqual(parent["exit"], 3)
        self.assertFalse(parent["timeout"])
        cached, _, _ = self.execute(self.case(instant=True))
        self.assertFalse(cached["accepted"])
        self.assertFalse(cached["reuse"])
        child, _, _ = self.execute(self.fallback_fixture(self.case(instant=True), parent, 4321))
        self.assertFalse(child["searchStarted"])
        self.assertIn("requires a confirmed native search timeout", child["verdict"])
        self.assertEqual(len(self.calls), 1)

    def test_java_rejects_corrupted_original_native_records_before_dispatch(self):
        self.response = (-15, True, "", refute_dispatch(1, RETRIEVAL_USE))
        fixture = self.case(reachable=True, depth=1)
        parent, _, (ref,) = self.execute(fixture)
        self.assertEqual(parent["result"], "no verdict", parent["verdict"])
        manifest = Path(ref["manifest"]["path"])
        original = formal.evidence.read(manifest)
        intent_path = manifest.with_name("intent.json")
        intent = formal.evidence.read(intent_path)
        receipt = Path(ref["receipt"])
        receipt_bytes = receipt.read_bytes()
        shutil.rmtree(fixture[0].staged.root)

        for fault in ("missing argv", "empty argv", "executable", "harness suffix", "harness dot segment",
                      "harness directory", "child argv", "normalized argv", "execution tail",
                      "seconds", "preflight verb", "preflight source", "missing preflight", "missing receipt",
                      "other manifest", "key", "intent", "parent log", "diagnostics"):
            with self.subTest(fault=fault):
                row = deepcopy(original)
                launch = self.case(reachable=True, depth=1)
                stderr = Path(original["stderr"])
                combined = Path(original["logPath"])
                saved_stderr, saved_combined = stderr.read_bytes(), combined.read_bytes()
                if fault == "missing argv":
                    del row["argv"]
                elif fault == "empty argv":
                    row["argv"] = []
                elif fault == "executable":
                    row["argv"][0] = str(self.quint)
                elif fault == "harness suffix":
                    row["argv"][3] = row["argv"][3].replace("bounded.qnt", "model.qnt")
                elif fault == "harness dot segment":
                    row["argv"][3] = row["argv"][3].replace("/bounded.qnt", "/./bounded.qnt")
                elif fault == "harness directory":
                    row["argv"][3] = str(launch[0].staged.harness)
                elif fault == "normalized argv":
                    row["inputs"]["case"]["argv"][3] = "<stage>/other/bounded.qnt"
                elif fault == "execution tail":
                    row["inputs"]["execution"]["argv"] += ["--backend", "veil"]
                elif fault == "seconds":
                    row["seconds"] = 179
                elif fault == "preflight verb":
                    row["preflight"][1]["argv"][2] = str(launch[0].staged.source)
                elif fault == "preflight source":
                    row["preflight"][1]["argv"][3] = str(launch[0].staged.source)
                elif fault == "missing preflight":
                    row["preflight"].pop()
                elif fault == "key":
                    row["key"] = "b" * 64
                elif fault == "diagnostics":
                    changed = saved_stderr.replace(b"1 steps", b"2 steps", 1)
                    stderr.write_bytes(changed)
                    combined.write_bytes(b"\n" + changed)
                    row["streams"].update(stderr=formal.evidence.describe(stderr),
                                          combined=formal.evidence.describe(combined))
                    row["logHash"] = row["streams"]["combined"]["sha256"]

                rekeyed = fault in {"normalized argv", "execution tail"}
                edited_ref = ref
                if rekeyed:
                    row["key"] = formal.evidence.key(row["inputs"])
                    edited_index = receipt.parent.parent / row["key"] / receipt.name
                    edited_index.parent.mkdir()
                    edited_ref = dict(ref, receipt=str(edited_index))
                linked = dict(parent, key=row["key"] if rekeyed else parent["key"], logHash=row["logHash"])
                if fault == "parent log":
                    linked["logHash"] = "b" * 64
                child = self.fallback_fixture(launch, linked, 4321)
                if fault == "child argv":
                    row["argv"] = list(child[0].argv)
                try:
                    self.rewrite_origin(row, edited_ref)
                    if rekeyed:
                        formal.evidence.write(intent_path, dict(intent, key=row["key"]), replace=True)
                    if fault == "missing receipt":
                        receipt.unlink()
                    elif fault == "other manifest":
                        alternate = manifest.with_name("other.json")
                        formal.evidence.write(alternate, row)
                        formal.evidence.write(receipt, {"manifest": formal.evidence.describe(alternate)},
                                              replace=True)
                    elif fault == "intent":
                        formal.evidence.write(intent_path, dict(intent, retry=True), replace=True)
                    failed, _, _ = self.execute(child)
                    self.assertFalse(failed["accepted"])
                    self.assertFalse(failed["searchStarted"])
                    if rekeyed:
                        self.assertIn("recorded native request", failed["verdict"])
                    elif fault in {"preflight verb", "preflight source", "missing preflight"}:
                        self.assertIn("recorded native preflight differs", failed["verdict"])
                    elif fault == "diagnostics":
                        self.assertIn("transcript failed rejudgement", failed["verdict"])
                    self.assertEqual(len(self.calls), 4)
                finally:
                    stderr.write_bytes(saved_stderr)
                    combined.write_bytes(saved_combined)
                    formal.evidence.write(manifest, original, replace=True)
                    formal.evidence.write(intent_path, intent, replace=True)
                    if rekeyed:
                        edited_index.unlink()
                    receipt.write_bytes(receipt_bytes)

    def test_public_verify_retries_java_only_on_a_distinct_endpoint(self):
        self.response = (-15, True, "", VERIFY_DISPATCH)

        def verify():
            _, work, output = self.case()
            return local_quint.verify(self.source, "safe", 0, "safe", work, output,
                                      "obligation", suite="retrieval")

        with mock.patch.object(native, "supervise", self.runner), \
             mock.patch.object(fallback, "supervise", self.runner), \
             mock.patch.object(local_quint, "allocate_endpoint", side_effect=[4321, 4322, 4323]) as allocate:
            with self.assertRaises(local_quint.LocalQuintError) as failed:
                verify()
            self.assertEqual(str(failed.exception), "obligation failed: native timeout")
            parent, = failed.exception.records
            self.assertEqual(parent["result"], "no verdict")
            self.assertIs(parent["accepted"], False)
            self.assertIs(parent["timeout"], True)
            self.assertEqual(parent["exit"], -15)
            self.assertIs(parent["logComplete"], True)
            reference = parent["attemptReference"]
            self.assertEqual(reference["key"], parent["key"])
            manifest = Path(reference["manifest"]["path"])
            self.assertEqual(formal.evidence.read(Path(reference["receipt"])),
                             {"manifest": reference["manifest"]})
            self.assertEqual(reference["manifest"], formal.evidence.describe(manifest))
            recorded = formal.evidence.read(manifest)
            for field in ("key", "result", "accepted", "timeout", "exit", "logComplete", "logHash"):
                self.assertEqual(recorded[field], parent[field], field)
            self.assertEqual(formal.evidence.digest(Path(recorded["logPath"])), recorded["logHash"])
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

    def test_public_verify_rejects_a_copy_with_an_unreviewed_origin(self):
        copied = self.root / self.source.relative_to(formal.ROOT)
        copied.parent.mkdir(parents=True)
        shutil.copyfile(self.source, copied)

        def verify(model):
            _, work, output = self.case()
            return local_quint.verify(model, "safe", 0, "safe", work, output, "obligation")

        with mock.patch.object(native, "supervise", self.runner):
            with mock.patch.object(local_quint, "CHECKOUT", self.root):
                with self.assertRaisesRegex(local_quint.LocalQuintError, "unrecognized origin") as failed:
                    verify(copied)
            rejected, = failed.exception.records
            self.assertTrue(rejected["searchStarted"])
            self.assertTrue(rejected["logComplete"])
            self.assertEqual(rejected["exit"], 0)
            self.assertFalse(rejected["accepted"])

            historical, accepted = verify(self.source)
            self.assertFalse(historical["accepted"])
            self.assertEqual(historical["attemptReference"], rejected["attemptReference"])
            self.assertTrue(accepted["accepted"], accepted["verdict"])
            self.assertFalse(accepted["reuse"])
            self.assertEqual(accepted["key"], rejected["key"])
            self.assertEqual(len(self.calls), 8)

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
