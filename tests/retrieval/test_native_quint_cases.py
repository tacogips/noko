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
CLIMODEL = ROOT / "odin/searchcli/model.qnt"
INDEXMODEL = ROOT / "odin/searchindex/model.qnt"
COLLECT = ROOT / "odin/connectors/webcollect/collect.qnt"
V = "raven: engine veil (default): checks every reachable state"
F = "raven: engine veil (refute fallback): checks every reachable state"
M = "raven: no violation in 20000 samples, which proves nothing; checking every reachable state with veil\n"
R = "nth in step, replaceAt in advance, nth in advance, replaceAt in clear"
C = "replaceAt in setw, nth in advance, nth in anyReq, nth in moved, nth in rows, nth in safe"
G = "replaceAt in setw, nth in advance, nth in anyReq, nth in moved, nth in rows"
B = ("nth in advance, replaceAt in advance, nth in bump, replaceAt in bump, nth in syncVerdict, "
     "nth in eligible, nth in readVerdict, nth in doQuery, nth in has, nth in safe, nth in framedState")
A = ("nth in framedState, nth in has, nth in advance, replaceAt in advance, nth in bump, replaceAt in bump, "
     "nth in syncVerdict, nth in eligible, nth in readVerdict, nth in doQuery, nth in safe")
W = "nth in pending, nth in dispose, replaceAt in dispose, nth in commit, nth in safe"
UNKNOWN = ("raven: no verdict: Quint did not report a verdict (quint verify exit 3)\n"
           "raven: --backend tlc also visits every reachable state (needs Java)\n")


def simulator(depth=8):
    return f"raven: engine simulator (refute): seed 42, 20000 samples, {depth} steps, 4 threads\n"


def veil(stem, uses):
    return f"{stem}, and that {uses} have a value\n" if uses else stem + "\n"


def assignment_value(value):
    if isinstance(value, dict):
        return "Rec(" + ", ".join(f"{json.dumps(k)}, {assignment_value(v)}" for k, v in value.items()) + ")"
    if isinstance(value, list):
        return "List(" + ", ".join(map(assignment_value, value)) + ")"
    return json.dumps(value)


def block(index, state):
    return f"[State {index}]\n" + "".join(f"{k} = {assignment_value(v)}\n" for k, v in sorted(state.items()))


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

    def executor(self, inspect=None, alter=None):
        """Only replace the coordinator boundary. Use the real runner and judge."""
        def execute(case, *, work_root, evidence, on_attempt):
            if inspect:
                inspect(case)
            cwd = Path(tempfile.mkdtemp(dir=work_root))
            out, err = cwd / "stdout", cwd / "stderr"
            cmd = case.command(cwd)
            run = case.runner(cmd, cwd, out, err, case.seconds)
            run.update(argv=cmd, seconds=case.seconds)
            log = evidence / f"{case.step}-attempt1.log"
            log.write_bytes(out.read_bytes() + b"\n" + err.read_bytes())
            if alter:
                case, run = alter(case, run)
            row = dict(run, **case.judge(run, cwd), key="fixture",
                       endpoint=case.endpoint, cwd=str(cwd), reuse=False,
                       logPath=str(log), logHash=native.sha(log))
            if case.artifact and row["accepted"]:
                case.artifact.write_bytes(Path(row["artifacts"][case.artifact.name]).read_bytes())
            on_attempt(row)
            return row, [row]

        return execute

    def verify(self, stdout, stderr, status=0, *, expect="safe", inv="safe", inspect=None,
               alter=None, model=MODEL, **options):
        binary = self.root / "raven"
        stdout = stdout.encode() if isinstance(stdout, str) else stdout
        stderr = stderr.encode() if isinstance(stderr, str) else stderr
        binary.write_text(f"#!{sys.executable}\n"
                          f"import sys\nsys.stdout.buffer.write({stdout!r})\n"
                          f"sys.stderr.buffer.write({stderr!r})\nsys.exit({status!r})\n")
        binary.chmod(0o700)
        with mock.patch.object(formal, "selected_raven", return_value=(binary, ROOT)), \
             mock.patch.object(formal, "execute_case", self.executor(inspect, alter), create=True):
            return lq.verify(model, inv, options.pop("depth", 8), expect, self.root, self.evidence,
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
            rows = self.verify("holds safe: veil, 1 state\n", veil(V, R),
                               inspect=inspect, argv_builder=builder, depth=0)
        self.assertEqual([(r["exit"], r["engine"], r["accepted"]) for r in rows], [(0, "veil", True)])
        self.assertIsNone(rows[0]["endpoint"])
        builder.assert_not_called()

    @staticmethod
    def trace(goal="neverReturn", op="search", indices=(0, 1), counters=(0, 1), *,
              engine="simulator", shown=None, status="Ok", count=2):
        first = {"inp": {"op": "init"}, "cur": {"shown": []}, "prev": {"shown": []}, "status": "Ok"}
        last = {"inp": {"op": op}, "cur": {"shown": [1] if shown is None else shown},
                "prev": {"shown": []}, "status": status}
        seed = ", seed 42" if engine == "simulator" else ""
        return ("".join(block(i, dict(s, bounded_used=n)) for i, n, s in zip(indices, counters, (first, last)))
                + f"violated {goal}: {engine}, {count} {'state' if count == 1 else 'states'}{seed}\n")

    def test_witness_depth_comes_from_states(self):
        rows = self.verify(self.trace(), simulator(), expect="reachable", inv="neverReturn",
                           inspect=lambda case: self.assertEqual(case.argv[-6:],
                               ("--seed", "42", "--sim-samples", "20000", "--sim-steps", "8")))
        self.assertEqual(rows[0]["witness_depth"], 1)
        self.assertEqual(rows[0]["seed"], 42)
        self.assertEqual(rows[0]["engine"], "rust")
        self.assertEqual(rows[0]["state_count"], 2)

    def test_bad_verdicts_retain_attempts_and_do_not_authorize_fallback(self):
        good, sim = self.trace(), simulator()
        cases = [
            (self.trace(goal="neverPublish"), sim, "property"),
            (self.trace(op="capture"), sim, "endpoint"),
            (good.replace('"op", "init"', '"op", "capture"'), sim, "initializer"),
            (self.trace(counters=(0, 2)), sim, "increment"),
            (self.trace(indices=(0, 2)), sim, "unordered"),
            (good.replace("seed 42", "seed 11"), sim, "seed"),
            (good, sim + veil(F, R), "alongside"),
            (good.rstrip(), sim, "truncated"),
            (good + good, sim, "final"),
            (good, sim + "error: partial operator\n", "failure"),
            (good, sim + good.splitlines()[-1] + "\n", "result on stderr"),
            (good, sim.rstrip(), "truncated stderr"),
            (good, sim.replace("seed 42", "seed 43"), "seed"),
            (good, sim.replace("20000 samples", "20001 samples"), "samples"),
            (good, sim.replace("8 steps", "1 steps"), "steps"),
            (good, sim.replace("4 threads", "3 threads"), "threads"),
            (good.replace(", seed 42", ""), sim, "seed"),
            (self.trace(count=1), sim, "count"),
            (good.replace("2 states", "2 state"), sim, "inflection"),
            (good.replace("2 states", "02 states"), sim, "final"),
            (good.replace("2 states", "0 states"), sim, "final"),
            (self.trace(engine="veil", count=3), sim + M + veil(F, R), "count"),
            (self.trace(engine="veil"), sim + veil(F, R) + M, "sequence"),
            (self.trace(engine="veil"), sim + veil(F, R), "sequence"),
            (self.trace(engine="veil"), veil(F, R), "sequence"),
            (self.trace(engine="veil").replace("2 states", "2 states, seed 42"),
             sim + M + veil(F, R), "seed"),
            ("banner\n" + good, sim, "header"),
            (good.replace('Rec("shown", List(1))', 'Rec("shown", List(1), "sh\\u006fwn", List(2))'),
             sim, "duplicate"),
            (good.replace("cur = Rec", "other = Rec", 1), sim, "variables"),
            (good.replace("bounded_used = 0", "bounded_used = true"), sim, "exact Quint integer"),
            (good.replace("bounded_used = 0", "bounded_used = 0\nbounded_used = 0"), sim, "duplicate"),
            (good.replace("List(1)", "List(1, )"), sim, "unsupported"),
            (good.replace('Rec("shown", List(1))', 'Rec("shown")'), sim, "unpaired"),
            (good.replace("List(1)", "Set(1)"), sim, "unsupported"),
            (good.replace("List(1)", "List(1)false"), sim, "delimiter"),
            (good.replace("List(1)", "1"), sim, "must be a list"),
            (good.replace('prev = Rec("shown", List())', 'prev = Rec("shown", List(7))', 1),
             sim, "initializer"),
            (good.replace("status = ", "Status = ", 1), sim, "variables"),
            (good.replace("\n", "\r\n"), sim, "control character"),
            (good, sim.encode() + b"\xff\n", "decode"),
        ]
        for i, (stdout, stderr, reason) in enumerate(cases):
            with self.subTest(reason=reason, index=i):
                sink = []
                step = f"failure-{i}"
                with mock.patch.object(lq, "_authorized_fallback") as java, \
                     mock.patch.object(lq, "_rust_control") as rust:
                    with self.assertRaisesRegex(lq.LocalQuintError, reason) as failed:
                        self.verify(stdout, stderr, expect="reachable", inv="neverReturn", step=step, sink=sink)
                java.assert_not_called()
                rust.assert_not_called()
                self.assertEqual(failed.exception.records, sink)
                self.assertEqual(json.loads((self.evidence / f"{step}.attempts.json").read_text()), sink)
                self.assertFalse(sink[0]["accepted"])
                self.assertEqual(sink[0]["artifacts"], {})

    def test_bound_rejects_depth_plus_one_and_last_state_must_violate(self):
        trace, result = self.trace().rsplit("violated ", 1)
        third = block(2, {"cur": {"shown": []}, "prev": {"shown": [1]}, "inp": {"op": "capture"},
                          "status": "Ok", "bounded_used": 2})
        stdout = trace + third + "violated " + result.replace("2 states", "3 states")
        for depth, reason in [(1, "bound"), (2, "endpoint")]:
            with self.subTest(depth=depth), self.assertRaisesRegex(lq.LocalQuintError, reason):
                self.verify(stdout, simulator(depth), expect="reachable", inv="neverReturn",
                            depth=depth, step=f"depth-{depth}")

    def test_automatic_definedness_rows_and_large_holds_counts(self):
        cases = [
            (MODEL, "retrieval", "model", "init", "safe", 8, R),
            (CLIMODEL, "search-operator", "model", "init", "safe", 8, C),
            (INDEXMODEL, "search-index", "model", "init", "inductive", 0, B),
            (INDEXMODEL, "search-index", "model", "anywhere", "inductive", 1, A),
            (COLLECT, "web-fetch", "collect", "init", "safe", 8, W),
        ]
        for i, (model, suite, module, init, inv, depth, uses) in enumerate(cases):
            with self.subTest(model=model, init=init):
                count = 10**42 if i else 1
                units = "state" if count == 1 else "states"
                row, = self.verify(f"holds {inv}: veil, {count} {units}\n", veil(V, uses),
                                   model=model, suite=suite, module=module, init=init, inv=inv,
                                   depth=depth, step=f"holds-{i}")
                self.assertEqual((row["engine"], row["seed"], row["state_count"], row["witness_depth"]),
                                 ("veil", None, count, None))

    def test_retrieval_and_search_endpoint_goals_on_native_wire(self):
        cases = [
            (MODEL, "retrieval", R, "neverPublish", "publish", "Ok", []),
            (MODEL, "retrieval", R, "neverReturn", "search", "Ok", [-10**42]),
            (MODEL, "retrieval", R, "neverRevoked", "finish", "Denied", []),
            (MODEL, "retrieval", R, "neverInterrupted", "publish", "Interrupted", []),
            (MODEL, "retrieval", R, "neverStale", "publish", "Stale", []),
            (CLIMODEL, "search-operator", G, "neverPublish", "publish", "Ok", [1, 2, 3]),
            (CLIMODEL, "search-operator", G, "neverBoth", "publish", "Ok", [1, 2, 3]),
            (CLIMODEL, "search-operator", G, "neverBusy", "capture", "Busy", []),
            (CLIMODEL, "search-operator", G, "neverDenied", "publish", "Denied", []),
            (CLIMODEL, "search-operator", G, "neverStale", "publish", "Stale", []),
            (CLIMODEL, "search-operator", G, "neverSource", "publish", "Source", []),
            (CLIMODEL, "search-operator", G, "neverInterrupted", "publish", "Interrupted", []),
        ]
        for i, (model, suite, uses, goal, op, status, shown) in enumerate(cases):
            with self.subTest(suite=suite, goal=goal):
                stdout = self.trace(goal, op, engine="veil", shown=shown, status=status)
                row, = self.verify(stdout, simulator() + M + veil(F, uses), expect="reachable",
                                   inv=goal, model=model, suite=suite, step=f"endpoint-{i}")
                self.assertEqual((row["engine"], row["seed"], row["state_count"], row["witness_depth"]),
                                 ("veil", None, 2, 1))
        with self.assertRaisesRegex(lq.LocalQuintError, "unknown suite"):
            self.verify(self.trace(), simulator(), expect="reachable", inv="neverReturn",
                        suite="search-operator", step="wrong-suite")

    def test_observed_assignment_shapes_and_independent_legacy_decoders(self):
        # Retrieval's nested records and lists and searchcli's large world/target
        # records are assembled independently from the parser.
        shared = {"shown": [], "name": 'escaped "\n\\ and ☃', "empty": [[], {}], "n": -(10**50)}
        for i, (model, suite, state) in enumerate([
            (MODEL, "retrieval", dict(shared, pend=[{"attempt": 0, "used": False}], pub=False)),
            (CLIMODEL, "search-operator", dict(shared, world=[{"perm": 1, "epoch": 1}], active=False)),
        ]):
            first = {"inp": {"op": "init"}, "cur": state, "prev": state, "status": "Ok", "bounded_used": 0}
            last = dict(first, inp={"op": "publish"}, cur=dict(state, shown=[1, 2, 3]), bounded_used=1)
            wire = (block(0, first) + block(1, last) + "violated neverPublish: simulator, 2 states, seed 42\n")

            def inspect(case):
                _, decoded = native.decode_native_transcript(case, wire.encode(), simulator().encode(), 0)
                self.assertEqual(decoded, [first, last])

            self.verify(wire, simulator(), model=model, suite=suite, expect="reachable",
                        inv="neverPublish", inspect=inspect, step=f"assignment-{i}")

        number = 10**50
        legacy = native.witness('[State 0] {"value":{"#bigint":"' + str(number)
                                + '"},"bounded_used":{"#bigint":"0"},"#meta":{}}\n', 0, ("value",))
        self.assertEqual(native.integer(legacy[0]["value"]), number)
        self.assertEqual(native.printed_state('{x: List({y: ["a", false, -7]})}'),
                         {"x": [{"y": ["a", False, -7]}]})
        for bad in ('{"x": {"z": 1, "z": 2}}', '{x: List({y: false, y: true})}', '{x: 1} tail'):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                native.printed_state(bad)
        with self.assertRaises(ValueError):
            native.integer({"#bigint": "01"})

    def test_definedness_diagnostics_reject_missing_extra_or_unrelated_uses(self):
        good = veil(V, R)
        labels = R.split(", ")
        diagnostics = [
            V + "\n", veil(V, C), veil(V, ", ".join(labels[:-1])), veil(V, R + ", " + labels[0]),
            veil(V, ", ".join(reversed(labels))), veil(V, R.replace("nth in step", "nth in unknown")),
            veil(V, R + ", imod in step"), good.replace(", and that", "; and that"),
            good.rstrip() + "; set fold uses Veil's iteration order\n", good + good,
            good + "extra text\n", veil(F, R),
        ]
        for i, stderr in enumerate(diagnostics):
            with self.subTest(stderr=stderr), self.assertRaisesRegex(lq.LocalQuintError, "diagnostic"):
                self.verify("holds safe: veil, 1 state\n", stderr, step=f"uses-{i}")

    def test_contrary_veil_verdicts_and_empty_holds_prefix(self):
        for i, (stdout, stderr, raw, reason) in enumerate([
            ("holds safe: veil, 1 state\n", veil(V, R), 1, "status"),
            ("extra\nholds safe: veil, 1 state\n", veil(V, R), 0, "prefix"),
            ("holds safe, inductive: veil, 1 state\n", veil(V, R), 0, "final"),
            ("holds safe: veil, 1 state\n", veil(V, R), 2, "final"),
        ]):
            with self.subTest(raw=raw, stdout=stdout), self.assertRaisesRegex(lq.LocalQuintError, reason):
                self.verify(stdout, stderr, raw, step=f"holds-bad-{i}")

        trace = self.trace("safe", engine="veil")
        for i, (out, err, expect, inv, count, depth) in enumerate([
            (trace, veil(V, R), "safe", "safe", 2, 1),
            ("holds neverReturn: veil, 7 states\n", simulator() + M + veil(F, R),
             "reachable", "neverReturn", 7, None),
        ]):
            with self.subTest(expect=expect), self.assertRaises(lq.LocalQuintError) as failed:
                self.verify(out, err, 1, expect=expect, inv=inv, step=f"contrary-{i}")
            row, = failed.exception.records
            self.assertEqual((row["exit"], row["engine"], row["state_count"], row["witness_depth"]),
                             (1, "veil", count, depth))
            self.assertFalse(row["accepted"])

    def test_native_argv_options_process_status_and_harness_are_bound(self):
        mutations = [
            ("absent argv", lambda run: {k: v for k, v in run.items() if k != "argv"}),
            ("other executable", lambda run: dict(run, argv=["/another/raven", *run["argv"][1:]])),
            ("other harness", lambda run: dict(run, argv=[*run["argv"][:3], "/outside/bounded.qnt",
                                                          *run["argv"][4:]])),
            ("other limit", lambda run: dict(run, seconds=179)),
            ("endpoint", lambda run: dict(run, endpoint="127.0.0.1:1234")),
            ("cleanup", lambda run: dict(run, cleanup="failed")),
            ("cancel", lambda run: dict(run, cancelled=15)),
            ("signal", lambda run: dict(run, signal=9)),
            ("launch", lambda run: dict(run, launch_error="failed")),
            ("logs", lambda run: dict(run, logComplete=False)),
            ("exit", lambda run: dict(run, exit=None)),
        ]
        for i, (name, mutate) in enumerate(mutations):
            with self.subTest(name=name), self.assertRaises(lq.LocalQuintError) as failed:
                self.verify("holds safe: veil, 1 state\n", veil(V, R), step=f"process-{i}",
                            alter=lambda case, run: (case, mutate(run)))
            row, = failed.exception.records
            self.assertEqual((row["accepted"], row["result"], row["artifacts"]), (False, "failed", {}))

        argv_mutations = [
            lambda args: [*args, "--backend", "veil"],
            lambda args: [*args, "--max-steps", "8"],
            lambda args: [*args, "--init", "bounded_init"],
            lambda args: [*args, "--invariant", "safe"],
            lambda args: args[:-2],
            lambda args: [*args[:3], args[3].replace("/odin/", "/./odin/"), *args[4:]],
            lambda args: [*args[:3], args[3].replace("/retrieval/", "/searchindex/"), *args[4:]],
            lambda args: ["raven", *args[1:]],
        ]
        for i, mutate in enumerate(argv_mutations):
            def alter(case, run):
                argv = mutate(run["argv"])
                return replace(case, argv=tuple(argv)), dict(run, argv=argv)

            with self.subTest(index=i), self.assertRaisesRegex(lq.LocalQuintError, "argv"):
                self.verify("holds safe: veil, 1 state\n", veil(V, R),
                            step=f"options-{i}", alter=alter)

        with self.assertRaisesRegex(lq.LocalQuintError, "harness"):
            self.verify("holds safe: veil, 1 state\n", veil(V, R), step="bound-mismatch",
                        alter=lambda case, run: (replace(case, depth=1), run))

    def test_native_rejudgement_uses_original_argv_and_current_staged_bytes(self):
        def restore_original_request(case, run):
            current = native.stage(MODEL, MODEL, self.root / "current-stage", ROOT, "model", "init", "step", 8)
            case.staged.root.rename(self.root / "closed-stage")
            self.assertFalse(Path(run["argv"][3]).exists())
            return replace(case, staged=current), run

        row, = self.verify("holds safe: veil, 1 state\n", veil(V, R), alter=restore_original_request)
        self.assertTrue(row["accepted"])

    def test_bare_veil_stem_needs_an_independently_total_selection(self):
        source = self.root / "model.qnt"
        source.write_text("module model { action init = true\n  action step = true\n  val safe = true\n}\n")
        with mock.patch.object(lq, "CHECKOUT", self.root):
            row, = self.verify("holds safe: veil, 1 state\n", veil(V, ""), model=source,
                               depth=0, purpose="overlap", step="total")
            self.assertTrue(row["accepted"])
            with self.assertRaisesRegex(lq.LocalQuintError, "no reviewed definedness"):
                self.verify("holds unknown: veil, 1 state\n", veil(V, ""), model=source,
                            inv="unknown", step="unknown")
            source.write_text(source.read_text().replace("val safe = true", "val safe = List(1)[0] == 1"))
            with self.assertRaisesRegex(lq.LocalQuintError, "no reviewed definedness"):
                self.verify("holds safe: veil, 1 state\n", veil(V, ""), model=source, step="partial")

    def test_no_verdict_requires_the_complete_pinned_wire(self):
        def timeout(case, run):
            return case, dict(run, timeout=True, exit=-9, signal=9)

        def judge(stdout, stderr, code, *, step, alter=None, result):
            with mock.patch.dict(os.environ, {"NOKO_FALLBACK_AUTHORIZATION": ""}), \
                 self.assertRaises(lq.LocalQuintError) as failed:
                self.verify(stdout, stderr, code, step=step, alter=alter)
            row, = failed.exception.records
            self.assertEqual(row["result"], result)
            self.assertFalse(row["accepted"])
            self.assertEqual(row["artifacts"], {})
            return row

        complete = veil(V, R)
        row = judge("", complete, 0, step="timeout", alter=timeout, result="no verdict")
        self.assertEqual((row["exit"], row["signal"]), (-9, 9))
        judge("", complete + UNKNOWN, 3, step="unknown", result="no verdict")
        for i, (stdout, stderr, alter) in enumerate([
            ("", V + "\n", timeout), ("", complete.rstrip(), timeout),
            ("", complete + UNKNOWN, timeout), ("", complete, None),
            ("", complete + UNKNOWN.splitlines(keepends=True)[1], None),
            ("", complete + UNKNOWN.replace("exit 3", "exit 2"), None),
            ("", complete + "raven: no verdict: undefined value\n" + UNKNOWN, None),
            ("", complete + "[State 0]\nbounded_used = 0\n" + UNKNOWN, None),
            ("[State 0]\n", complete + UNKNOWN, None), ("holds safe: veil, 1 state\n", complete, timeout),
        ]):
            with self.subTest(index=i), mock.patch.object(lq, "_authorized_fallback") as fallback_call:
                judge(stdout, stderr, 3, step=f"incomplete-{i}", alter=alter, result="failed")
                fallback_call.assert_not_called()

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

    def test_depth_one_weak_control_wire_and_product(self):
        weak = self.root / "weak.qnt"
        weak.write_bytes(INDEXMODEL.read_bytes().replace(native.WEAK_FACT.encode(), b""))
        artifact = self.evidence / "induction-control.itf.json"
        options = dict(model=weak, original=INDEXMODEL, suite="search-index", init="anywhere", depth=1,
                       inv="inductive", expect="reachable", step="quint-induction-control", artifact=artifact)
        frame = {"head": {"exists": True, "gen": 10**42}, "sh": {"on": True, "gen": 10**42}}
        first = {"cur": frame, "prev": frame, "inp": {"op": "init"}, "status": "Ok", "bounded_used": 0}
        last = dict(first, inp={"op": "publish"}, bounded_used=1)
        result = "violated inductive: veil, 2 states\n"
        diagnostics = simulator(1) + M + veil(F, A)
        row, = self.verify(block(0, first) + block(1, last) + result, diagnostics, **options)
        self.assertEqual((row["engine"], row["seed"], row["state_count"], row["witness_depth"]),
                         ("veil", None, 2, 1))
        projected = json.loads(artifact.read_text())
        self.assertEqual(projected["vars"], ["cur", "prev", "inp", "status"])
        self.assertEqual(projected["states"], [
            native.itf_value({name: state[name] for name in projected["vars"]}) for state in (first, last)
        ])
        artifact.unlink()
        attempts = self.evidence / "quint-induction-control.attempts.json"
        attempts.unlink()
        missing = {name: value for name, value in last.items() if name != "cur"}
        with mock.patch.object(lq, "_rust_control", side_effect=lambda formal, case, row, *_: row) as rust:
            with self.assertRaises(lq.LocalQuintError) as failed:
                self.verify(block(0, first) + block(1, missing) + result, diagnostics, **options)
        rust.assert_called_once()
        self.assertEqual(failed.exception.records[0]["result"], "artifact needed")
        self.assertFalse(artifact.exists())
        attempts.unlink()

        bad = dict(missing, prev=dict(frame, sh={"on": False, "gen": 10**42}))
        with mock.patch.object(lq, "_rust_control") as rust, self.assertRaisesRegex(lq.LocalQuintError, "frame"):
            self.verify(block(0, first) + block(1, bad) + result, diagnostics, **options)
        rust.assert_not_called()
        self.assertFalse(artifact.exists())

    def test_depth_one_no_verdict_requires_simulator_miss_and_exact_weak_veil_dispatch(self):
        weak = self.root / "weak.qnt"
        weak.write_bytes(INDEXMODEL.read_bytes().replace(native.WEAK_FACT.encode(), b""))
        options = dict(model=weak, original=INDEXMODEL, suite="search-index", init="anywhere", depth=1,
                       inv="inductive", expect="reachable")
        complete = simulator(1) + M + veil(F, A)
        for i, (stderr, code, timeout, expected) in enumerate([
            (complete, 0, True, "no verdict"), (complete + UNKNOWN, 3, False, "no verdict"),
            (simulator(1), 0, True, "failed"), (simulator(1) + M, 0, True, "failed"),
            (simulator(1) + M + F + "\n", 0, True, "failed"),
            (simulator(1) + M + veil(F, B), 0, True, "failed"),
            (simulator() + M + veil(F, A), 0, True, "failed"),
        ]):
            def alter(case, run):
                return case, (dict(run, exit=-15, signal=15, timeout=True) if timeout else run)

            with self.subTest(index=i), mock.patch.dict(os.environ, {"NOKO_FALLBACK_AUTHORIZATION": ""}):
                with self.assertRaises(lq.LocalQuintError) as failed:
                    self.verify("", stderr, code, step=f"weak-timeout-{i}", alter=alter, **options)
            row, = failed.exception.records
            self.assertEqual((row["accepted"], row["result"], row["artifacts"]), (False, expected, {}))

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
        log.write_text("\n" + simulator(1) + M + veil(F, A))
        row = {"logPath": str(log), "logHash": native.sha(log), "key": "native-key",
               "result": "no verdict", "exit": -15, "timeout": True, "cleanup": "complete"}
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
            (case, dict(row, exit=2, timeout=False), entry),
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
        self.source.write_text('module model { import dep.* from "./dep"\n'
                               '  action init = true\n  action step = true\n  val safe = true\n}\n')
        self.dep = self.root / "dep.qnt"
        self.dep.write_text('module dep { pure val x = 1 }\n')
        self.staged_count = 0

    def runner(self, argv, cwd, stdout, stderr, seconds, env=None):
        self.calls.append((list(argv), cwd, seconds))
        code, timeout = self.responses.pop(0)
        Path(stdout).write_text("holds safe: veil, 1 state\n" if code == 0 else "")
        Path(stderr).write_text(veil(V, ""))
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
