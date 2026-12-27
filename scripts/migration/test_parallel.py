"""Offline controls for parallel.py. Fixtures are local Git repositories with a stub features.py.

No model, network, credential or real Riela is used.
"""
import contextlib
import hashlib
import io
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

import parallel

A, B, C = "graphql-runtime", "quota-operator", "standalone-profiles"
REAL_PINNED = parallel.pinned_python

STUB = '''\
import hashlib, os, pathlib, sys, time
ROOT = pathlib.Path(__file__).resolve().parents[2]
FEATURES = {"graphql-runtime": {}, "quota-operator": {}, "standalone-profiles": {}, "workflow-usage": {}}


def features_dir(root):
    path = pathlib.Path(root) / ".raven" / "features"
    path.mkdir(parents=True, exist_ok=True)
    return path


def prepare_output(root):
    key = "shared" if os.environ.get("PT_SHARED_RAVEN") else hashlib.sha256(str(root).encode()).hexdigest()
    home = pathlib.Path(os.environ["ODIN_BUILD_ROOT"]) / "raven-homes" / key
    home.mkdir(parents=True, exist_ok=True)
    link = pathlib.Path(root) / ".raven"
    if not link.exists():
        link.symlink_to(home)


def materialize(feature, definitions, run, root=ROOT):
    base = pathlib.Path(definitions) / ("noko-" + feature)
    base.mkdir(parents=True)
    (base / "workflow.json").write_text("{}\\n")
    return base


def validate_bundle(feature, base):
    if os.environ.get("PT_BAD_VALIDATE") == feature:
        raise SystemExit("validator rejected " + feature)
    with open(ROOT / ".raven" / "validated.log", "a") as log:
        log.write(str(base) + "\\n")


def wait_for(names, directory):
    end = time.monotonic() + 30
    while not all((directory / (n + ".start")).exists() for n in names):
        if time.monotonic() > end:
            raise SystemExit(9)
        time.sleep(0.02)


if __name__ == "__main__":
    feature = sys.argv[-1]
    run = features_dir(ROOT) / (feature + ".run")
    run.mkdir(exist_ok=True)
    print(feature, "entry design-review run", run, flush=True)
    here = pathlib.Path(os.environ["PT_DIR"])
    with open(here / (feature + ".count"), "a") as count:
        count.write("x\\n")
    active = here / "active"
    active.mkdir(exist_ok=True)
    (active / feature).write_text("x")
    (here / (feature + ".start")).write_text("\\n".join(
        [str(time.time()), str(os.getpid()), str(ROOT), os.environ["TMPDIR"]]))
    names = [n for n in os.environ.get("PT_BARRIER", "").split(",") if n]
    if feature in names:
        wait_for(names, here)
    with open(here / "peak.log", "a") as peak:
        peak.write(str(len(os.listdir(active))) + "\\n")
    if feature in os.environ.get("PT_HANG", "").split(","):
        time.sleep(60)
    time.sleep(0.3)
    (here / (feature + ".end")).write_text(str(time.time()))
    (active / feature).unlink()
    if feature in os.environ.get("PT_FAIL", "").split(","):
        raise SystemExit(3)
    print("accepted", feature, "sess", run / "run.jsonl", flush=True)
'''


def g(cwd, *args):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True,
                          text=True).stdout.strip()


def commit(repo, message):
    g(repo, "commit", "-q", "-m", message)
    return g(repo, "rev-parse", "HEAD")


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


class ParallelCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="parallel test ")
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        self.build = self.tmp / "build root"
        self.signal = self.tmp / "signals"
        self.signal.mkdir()
        env = {"ODIN_BUILD_ROOT": str(self.build), "PT_DIR": str(self.signal),
               "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
               "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"}
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)
        for key in ("PT_BARRIER", "PT_FAIL", "PT_HANG", "PT_SHARED_RAVEN", "PT_BAD_VALIDATE"):
            os.environ.pop(key, None)
        patcher = mock.patch.object(parallel, "pinned_python", lambda: [sys.executable, "-B"])
        patcher.start()
        self.addCleanup(patcher.stop)
        self.source = self.make_source()

    def make_source(self, missing_pin=False):
        src = self.tmp / "source repo" / "noko"
        sub = src / "vendor" / "sub"
        inner = sub / "deps" / "inner"
        for repo in (inner, sub, src):
            repo.mkdir(parents=True, exist_ok=True)
            g(repo, "init", "-q", "-b", "main")
        write(inner / "a.txt", "one")
        g(inner, "add", "a.txt")
        self.inner_pin = commit(inner, "i1")
        write(inner / "a.txt", "two")
        g(inner, "add", "a.txt")
        self.inner_new = commit(inner, "i2")
        write(sub / "b.txt", "b")
        g(sub, "add", "b.txt")
        g(sub, "update-index", "--add", "--cacheinfo", f"160000,{self.inner_pin},deps/inner")
        self.sub_pin = commit(sub, "s1")
        g(sub, "update-index", "--cacheinfo", f"160000,{self.inner_new},deps/inner")
        write(sub / "c.txt", "c")
        g(sub, "add", "c.txt")
        self.sub_new = commit(sub, "s2")
        write(src / "scripts/migration/features.py", STUB)
        write(src / "scripts/migration/run_workflow.py", "")
        write(src / "scripts/odin_paths.py", (parallel.ROOT / "scripts/odin_paths.py").read_text())
        write(src / "scripts/migration/durable.py", "")
        write(src / "scripts/check-workflow-roles.py", "")
        template = src / parallel.TEMPLATE
        write(template / "workflow.json", json.dumps({"nodes": [{"nodeFile": "nodes/node.json"}]}))
        for name in ("nodes/node.json", "handoff.py", "prompts/design-review.md", "prompts/review.md"):
            write(template / name, "")
        write(src / ".gitignore", ".raven\n_apalache-out\n.riela/\n/bin/\nignored.txt\n")
        write(src / "notes.txt", "committed")
        write(src / "staged.txt", "committed")
        g(src, "add", ".gitignore", "notes.txt", "staged.txt", "scripts")
        pin = "1" * 40 if missing_pin else self.sub_pin
        g(src, "update-index", "--add", "--cacheinfo", f"160000,{pin},vendor/sub")
        self.head = commit(src, "m1")
        return src

    def dirty(self):
        write(self.source / "notes.txt", "modified")
        write(self.source / "staged.txt", "staged")
        g(self.source, "add", "staged.txt")
        write(self.source / "untracked.txt", "u")
        write(self.source / "ignored.txt", "i")

    def state(self):
        files = sorted(p for p in self.source.rglob("*") if p.is_file() and ".git" not in p.parts
                       and "vendor" not in p.parts)
        digest = [(str(p), hashlib.sha256(p.read_bytes()).hexdigest()) for p in files]
        return (g(self.source, "status", "--porcelain", "--ignored", "-uall"),
                g(self.source, "rev-parse", "HEAD"), g(self.source, "diff", "--cached"), digest)

    def run_main(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                code = parallel.main(list(argv), source=self.source)
            except SystemExit as stop:
                code = stop.code
        return code, out.getvalue(), err.getvalue()

    def record(self):
        found = list(self.build.glob("*/parallel.*/batch.json"))
        self.assertEqual(len(found), 1)
        return json.loads(found[0].read_text())

    def spans(self, names):
        rows = {}
        for name in names:
            start = (self.signal / (name + ".start")).read_text().split("\n")
            end = float((self.signal / (name + ".end")).read_text())
            rows[name] = (float(start[0]), end, start[2], start[3])
        return rows


class RequestTests(ParallelCase):
    def test_invalid_requests_allocate_nothing(self):
        for argv in ([A, A], [A, "nope"], ["--jobs", "0", A], ["--jobs", "x", A], ["--jobs", "01", A],
                     ["--jobs", "-1", A], ["--jobs", "1", "--jobs", "2", A], ["--job", "2", A],
                     ["--prepare-only", "--prepare-only", A], []):
            with self.subTest(argv=argv):
                code, _, _ = self.run_main(*argv)
                self.assertNotEqual(code, 0)
                self.assertFalse(self.build.exists())

    def test_help_has_no_effects(self):
        code, out, _ = self.run_main("--help")
        self.assertEqual(code, 0)
        self.assertIn("--prepare-only", out)
        self.assertFalse(self.build.exists())

    def test_changed_tooling_is_rejected_before_allocation(self):
        write(self.source / "scripts/migration/features.py", STUB + "# edit\n")
        code, _, err = self.run_main("--prepare-only", A)
        self.assertEqual(code, 2)
        self.assertIn("tooling", err)
        self.assertFalse(self.build.exists())


class PrepareTests(ParallelCase):
    def test_real_candidate_prepares_and_validates_staged_definition(self):
        imports = ("scripts/migration/evidence.py", "scripts/migration/recovery.py")
        for path in (*parallel.TOOLING, *imports):
            shutil.copy2(parallel.ROOT / path, self.source / path)
        g(self.source, "add", "scripts")
        head = commit(self.source, "real candidate tooling")
        self.assertEqual(parallel.snapshot(self.source), head)

        template = self.source / parallel.TEMPLATE
        shutil.rmtree(template)
        parallel.stage_template(parallel.ROOT, self.source)
        write(template / "prompts/unused.md", "excluded")
        write(self.source / ".riela/sessions/old", "excluded")
        write(self.source / ".raven/features/old", "excluded")
        with mock.patch.dict(os.environ, {"RAVEN_BUILD_ROOT": str(self.tmp / "private raven builds")}):
            job = parallel.Job(A, self.tmp / "real batch", self.source, self.build)
            self.addCleanup(job.close)
            job.start(head)
            exe = job.workspace / "bin/raven"
            exe.parent.mkdir()
            shutil.copy2(parallel.ROOT / "bin/raven", exe)
            self.assertEqual(g(job.workspace, "status", "--porcelain", "-uall"), "")
            self.assertFalse((job.workspace / parallel.TEMPLATE / "prompts/unused.md").exists())
            self.assertFalse((job.workspace / ".riela/sessions").exists())
            self.assertFalse((job.workspace / ".raven").exists())
            attempt = subprocess.run([*job.python, "-c", parallel.PREPARE_CODE, job.name],
                                     cwd=job.workspace, env=job.env, check=False, capture_output=True,
                                     text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(attempt.returncode, 0, attempt.stdout + attempt.stderr)
            tagged = dict(line.split(" ", 1) for line in attempt.stdout.splitlines()
                          if line.startswith(("RAVEN ", "BUNDLE ")))
            output = Path(tagged["RAVEN"])
            self.assertTrue(output.is_relative_to(self.tmp / "private raven builds"))
            self.assertTrue(output.samefile(job.workspace / ".raven"))
            bundle = Path(tagged["BUNDLE"])
            self.assertTrue((bundle / "workflow.json").is_file())
            self.assertTrue(bundle.resolve().is_relative_to(output))
            self.assertFalse((output / "features/old").exists())
            self.assertEqual(g(job.workspace, "status", "--porcelain", "-uall"), "")

    def test_missing_or_linked_template_input_refuses_candidate(self):
        node = self.source / parallel.TEMPLATE / "nodes/node.json"
        node.unlink()
        for linked in (False, True):
            with self.subTest(linked=linked):
                if linked:
                    node.symlink_to(self.source / "notes.txt")
                job = parallel.Job(A, self.tmp / str(linked), self.source, self.build)
                self.addCleanup(job.close)
                with self.assertRaisesRegex(parallel.Failure, "node.json"):
                    job.start(self.head)
                self.assertFalse((job.workspace / parallel.TEMPLATE).exists())
                self.assertFalse((job.workspace / ".raven").exists())

    def test_prepare_only_makes_exact_isolated_candidates(self):
        self.dirty()
        before = self.state()
        code, out, _ = self.run_main("--prepare-only", A, B)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.state(), before)
        data = self.record()
        self.assertEqual(data["base"], self.head)
        rows = data["features"]
        self.assertEqual(set(rows), {A, B})
        self.assertEqual(len({r["workspace"] for r in rows.values()}), 2)
        self.assertEqual(len({os.path.realpath(r["raven"]) for r in rows.values()}), 2)
        for name, row in rows.items():
            work = Path(row["workspace"])
            self.assertEqual(row["state"], "prepared")
            self.assertIn(" ", str(work))
            self.assertTrue(str(work).startswith(str(self.build.resolve())))
            self.assertEqual(g(work, "rev-parse", "HEAD"), self.head)
            self.assertEqual(g(work / "vendor/sub", "rev-parse", "HEAD"), self.sub_pin)
            self.assertEqual(g(work / "vendor/sub/deps/inner", "rev-parse", "HEAD"), self.inner_pin)
            self.assertEqual((work / "vendor/sub/deps/inner/a.txt").read_text(), "one")
            self.assertFalse((work / "vendor/sub/c.txt").exists())
            self.assertEqual(g(work, "status", "--porcelain", "-uall"), "")
            self.assertFalse((work / "untracked.txt").exists() or (work / "ignored.txt").exists())
            self.assertEqual((work / "notes.txt").read_text(), "committed")
            self.assertTrue(Path(row["bundle"]).is_dir())
            self.assertTrue((work / ".raven/validated.log").read_text().strip().endswith(
                f"noko-{name}"))
        self.assertEqual(list(self.signal.iterdir()), [])
        self.assertFalse(list(self.build.glob("*/parallel.*/*/logs/run.out")))

    def test_missing_pin_fails_without_launch(self):
        self.source = self.make_source(missing_pin=True)
        code, out, _ = self.run_main(A)
        self.assertEqual(code, 1)
        row = self.record()["features"][A]
        self.assertEqual(row["state"], "prepare-failed")
        self.assertIn("missing", row["note"])
        self.assertEqual(list(self.signal.iterdir()), [])

    def test_validator_failure_blocks_every_launch(self):
        os.environ["PT_BAD_VALIDATE"] = B
        code, _, _ = self.run_main(A, B)
        self.assertEqual(code, 1)
        rows = self.record()["features"]
        self.assertEqual(rows[B]["state"], "prepare-failed")
        self.assertEqual(rows[A]["state"], "prepared")
        self.assertEqual(list(self.signal.iterdir()), [])

    def test_shared_raven_output_is_rejected(self):
        os.environ["PT_SHARED_RAVEN"] = "1"
        code, out, _ = self.run_main(A, B)
        self.assertEqual(code, 1)
        self.assertIn("share Raven", out)
        self.assertEqual(list(self.signal.iterdir()), [])

    def test_source_head_moving_blocks_launch(self):
        real = parallel.check_isolation

        def move(*args):
            real(*args)
            write(self.source / "later.txt", "x")
            g(self.source, "add", "later.txt")
            commit(self.source, "later")

        with mock.patch.object(parallel, "check_isolation", move):
            code, out, _ = self.run_main(A)
        self.assertEqual(code, 1)
        self.assertIn("moved", out)
        self.assertEqual(self.record()["base"], self.head)
        self.assertEqual(list(self.signal.iterdir()), [])


class RunTests(ParallelCase):
    def peak(self):
        """Highest number of workers simultaneously active, recorded by the fake worker itself."""
        return max(int(x) for x in (self.signal / "peak.log").read_text().split())

    def test_bounded_concurrency_with_barrier(self):
        os.environ["PT_BARRIER"] = f"{A},{B}"
        code, out, _ = self.run_main("--jobs", "2", A, B, C)
        self.assertEqual(code, 0, out)
        spans = self.spans([A, B, C])
        self.assertEqual(self.peak(), 2)
        self.assertGreaterEqual(spans[C][0], min(spans[A][1], spans[B][1]))
        self.assertEqual(len({s[2] for s in spans.values()}), 3)
        self.assertEqual(len({s[3] for s in spans.values()}), 3)
        rows = self.record()["features"]
        self.assertEqual({r["state"] for r in rows.values()}, {"accepted"})
        for name, row in rows.items():
            self.assertTrue(Path(row["workspace"]).is_dir())
            self.assertTrue(row["run_dir"].endswith(name + ".run"))
        self.assertIn("awaiting integration", out)

    def test_default_jobs_is_two(self):
        os.environ["PT_BARRIER"] = f"{A},{B}"
        code, _, _ = self.run_main(A, B)
        self.assertEqual(code, 0)
        self.assertEqual(self.record()["jobs"], 2)

    def test_serial_mode_peaks_at_one(self):
        code, _, _ = self.run_main("--jobs", "1", A, B, C)
        self.assertEqual(code, 0)
        self.assertEqual(self.peak(), 1)

    def test_failure_keeps_sibling_and_never_retries(self):
        os.environ["PT_BARRIER"] = f"{A},{B}"
        os.environ["PT_FAIL"] = A
        code, out, _ = self.run_main("--jobs", "2", A, B)
        self.assertEqual(code, 1)
        rows = self.record()["features"]
        self.assertEqual(rows[A]["state"], "failed")
        self.assertEqual(rows[A]["exit"], 3)
        self.assertEqual(rows[B]["state"], "accepted")
        for name in (A, B):
            self.assertEqual((self.signal / (name + ".count")).read_text(), "x\n")
            self.assertTrue(Path(rows[name]["workspace"]).is_dir())
            self.assertTrue((Path(rows[name]["logs"]) / "run.out").is_file())
        self.assertIn(B, out.split("awaiting integration")[-1])
        self.assertNotIn(A, out.split("awaiting integration")[-1])

    def test_cancellation_reaps_child_and_keeps_evidence(self):
        os.environ["PT_HANG"] = A
        cancel, result = threading.Event(), []
        thread = threading.Thread(target=lambda: result.append(self.quiet_execute(cancel)))
        thread.start()
        deadline = time.monotonic() + 30
        start = self.signal / (A + ".start")
        while not start.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(start.exists())
        pid = int(start.read_text().split("\n")[1])
        cancel.set()
        thread.join(30)
        self.assertFalse(thread.is_alive())
        self.assertEqual(result, [1])
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        rows = self.record()["features"]
        self.assertEqual({r["state"] for r in rows.values()}, {"cancelled"})
        self.assertFalse((self.signal / (B + ".start")).exists())
        for row in rows.values():
            self.assertTrue(Path(row["workspace"]).is_dir())

    def quiet_execute(self, cancel):
        with contextlib.redirect_stdout(io.StringIO()):
            return parallel.execute([A, B], 1, False, self.source, cancel)

    def test_exit_zero_without_accepted_line_is_not_accepted(self):
        stub = self.source / "scripts/migration/features.py"
        text = stub.read_text().replace('    print("accepted", feature, "sess", run / "run.jsonl", flush=True)\n', "")
        write(stub, text)
        g(self.source, "add", "scripts/migration/features.py")
        self.head = commit(self.source, "no acceptance line")
        code, _, _ = self.run_main(A)
        self.assertEqual(code, 1)
        row = self.record()["features"][A]
        self.assertEqual(row["state"], "failed")
        self.assertEqual(row["exit"], 0)

    def test_record_is_atomic_json_and_tags_keep_spaces(self):
        record = parallel.Record(self.tmp / "r.json", self.head)
        record.set(A, state="pending")
        self.assertEqual(json.loads((self.tmp / "r.json").read_text())["features"][A]["state"], "pending")
        log = self.tmp / "out"
        log.write_text("not accepted A s p\n")
        self.assertIsNone(parallel.tagged(log, "accepted"))
        log.write_text("accepted A sid /p with space\n")
        self.assertEqual(parallel.tagged(log, "accepted"), "A sid /p with space")


FAKE_MISE = """\
import json, os, sys
with open(os.environ["PT_MISE_LOG"], "a") as log:
    log.write(json.dumps([os.getcwd(), sys.argv[1:5]]) + "\\n")
rest = sys.argv[sys.argv.index("--") + 2:]
os.execv(sys.executable, [sys.executable] + rest)
"""


class InterpreterTests(ParallelCase):
    """The public command works from an interpreter without tomllib by handing off to mise."""

    def setUp(self):
        super().setUp()
        for target, value in ((parallel, REAL_PINNED),):
            patcher = mock.patch.object(target, "pinned_python", value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def no_tomllib(self):
        patcher = mock.patch.object(parallel.importlib.util, "find_spec", lambda name: None)
        patcher.start()
        self.addCleanup(patcher.stop)

    def fake_mise(self):
        """Stand-in mise in a private PATH entry. It logs argv and runs this interpreter."""
        bin_dir = self.tmp / "fake bin"
        write(bin_dir / "mise", f"#!{sys.executable}\n" + FAKE_MISE)
        (bin_dir / "mise").chmod(0o700)
        log = self.tmp / "mise.log"
        patcher = mock.patch.dict(os.environ, {"PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                                               "PT_MISE_LOG": str(log)})
        patcher.start()
        self.addCleanup(patcher.stop)
        return log

    def test_current_interpreter_is_kept_when_it_has_tomllib(self):
        with mock.patch.object(parallel.importlib.util, "find_spec", lambda name: object()):
            self.assertEqual(parallel.pinned_python(), [sys.executable, "-B"])

    def test_missing_tomllib_hands_off_to_mise_argv(self):
        self.no_tomllib()
        self.fake_mise()
        argv = parallel.pinned_python()
        self.assertEqual(argv[1:], ["exec", "--", "python3", "-B"])
        self.assertEqual(os.path.basename(argv[0]), "mise")

    def test_missing_tomllib_without_mise_fails_closed(self):
        self.no_tomllib()
        with mock.patch.object(parallel.shutil, "which", lambda name: None):
            with self.assertRaises(parallel.Failure):
                parallel.pinned_python()
            code, _, _ = self.run_main("--prepare-only", A)
        self.assertEqual(code, 1)
        self.assertEqual(self.record()["features"][A]["state"], "prepare-failed")
        self.assertEqual(list(self.signal.iterdir()), [])

    def test_prepare_and_run_use_mise_in_each_private_checkout(self):
        self.no_tomllib()
        log = self.fake_mise()
        code, out, _ = self.run_main("--jobs", "2", A, B)
        self.assertEqual(code, 0, out)
        rows = self.record()["features"]
        self.assertEqual({r["state"] for r in rows.values()}, {"accepted"})
        calls = [json.loads(line) for line in log.read_text().splitlines()]
        self.assertEqual(len(calls), 4)
        self.assertTrue(all(c[1] == ["exec", "--", "python3", "-B"] for c in calls))
        places = [os.path.realpath(c[0]) for c in calls]
        for row in rows.values():
            self.assertEqual(places.count(os.path.realpath(row["workspace"])), 2)

    def test_prepare_only_through_mise_never_runs_features(self):
        self.no_tomllib()
        log = self.fake_mise()
        code, out, _ = self.run_main("--prepare-only", A)
        self.assertEqual(code, 0, out)
        self.assertEqual(len(log.read_text().splitlines()), 1)
        self.assertEqual(list(self.signal.iterdir()), [])

    def test_cancellation_reaps_the_child_behind_mise(self):
        self.no_tomllib()
        self.fake_mise()
        os.environ["PT_HANG"] = A
        cancel, result = threading.Event(), []

        def go():
            with contextlib.redirect_stdout(io.StringIO()):
                result.append(parallel.execute([A], 1, False, self.source, cancel))

        thread = threading.Thread(target=go)
        thread.start()
        start = self.signal / (A + ".start")
        deadline = time.monotonic() + 30
        while not start.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(start.exists())
        pid = int(start.read_text().split("\n")[1])
        cancel.set()
        thread.join(30)
        self.assertEqual(result, [1])
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)


class Named:
    def __init__(self, name):
        self.name = name


class Sampler:
    """Injected load readings with a call count."""

    def __init__(self, value):
        self.value, self.calls = value, 0

    def __call__(self):
        self.calls += 1
        if isinstance(self.value, BaseException):
            raise self.value
        return self.value


class PoolHarness:
    """Runs parallel.run_pool with event-controlled blocking workers in a thread."""

    def __init__(self, case, names, workers, limit, sample, fail=(), cancel=None):
        self.names, self.fail = names, set(fail)
        self.cancel = cancel or threading.Event()
        self.gates = {n: threading.Event() for n in names}
        self.lock = threading.Lock()
        self.started, self.active, self.peak = [], 0, 0
        self.record = parallel.Record(case.tmp / "pool.json", "base")
        for name in names:
            self.record.set(name, state="pending")
        self.out = io.StringIO()

        def run():
            with contextlib.redirect_stdout(self.out):
                parallel.run_pool([Named(n) for n in names], workers, self.record, self.cancel,
                                  limit, sample)

        case.patch_live(self.live)
        self.thread = threading.Thread(target=run)
        self.thread.start()
        case.addCleanup(self.finish)

    def live(self, job, record, cancel):
        with self.lock:
            self.started.append(job.name)
            self.active += 1
            self.peak = max(self.peak, self.active)
        record.set(job.name, state="running")
        end = time.monotonic() + 15
        while not (self.gates[job.name].is_set() or cancel.is_set() or time.monotonic() > end):
            time.sleep(0.01)
        with self.lock:
            self.active -= 1
        if cancel.is_set() and not self.gates[job.name].is_set():
            record.set(job.name, state="cancelled")
        else:
            record.set(job.name, state="failed" if job.name in self.fail else "accepted")

    def release(self, *names):
        for name in names:
            self.gates[name].set()

    def until(self, check, seconds=10):
        end = time.monotonic() + seconds
        while not check() and time.monotonic() < end:
            time.sleep(0.01)
        return check()

    def settle(self):
        time.sleep(0.6)  # three polls, enough for a wrongful refill to show

    def finish(self):
        self.release(*self.names)
        self.thread.join(15)

    def states(self):
        return {n: self.record.state(n) for n in self.names}


class LoadTests(ParallelCase):
    def patch_live(self, fake):
        patcher = mock.patch.object(parallel, "live", fake)
        patcher.start()
        self.addCleanup(patcher.stop)

    def names(self, count):
        return [f"f{i}" for i in range(1, count + 1)]

    def test_valid_options_parse(self):
        parse = parallel.build_parser().parse_args
        self.assertEqual(parse(["--load-limit", "1.5", A]).load_limit, 1.5)
        self.assertEqual(parse(["--load-limit=2", A]).load_limit, 2.0)
        self.assertIsNone(parse([A]).load_limit)
        self.assertEqual(parse(["--load-limit", "1" * 32, A]).load_limit, float("1" * 32))
        self.assertEqual(parse(["--load-limit", "0." + "0" * 29 + "1", A]).load_limit, 1e-30)

    def test_invalid_limits_allocate_nothing(self):
        bad = ["0", "0.0", "00", "-1", "+1", ".5", "1.", "1e3", "1E3", "nan", "inf", "infinity", "-inf",
               "1_0", " 1", "1 ", "1\n", "1,5", "x", "", "٣", "1" * 33, "1" * 40 + ".5"]
        cases = [["--load-limit", text, A] for text in bad]
        cases += [["--load-limit", A], ["--load-limit"], ["--load-limit=", A], ["--load", "1", A],
                  ["--load-limit", "1", "--load-limit", "2", A],
                  ["--load-limit=1", "--load-limit", "2", A], ["--load-limits", "1", A],
                  ["--load-limit", "1", "--jobs", "1", "--jobs", "1", A]]
        for argv in cases:
            with self.subTest(argv=argv):
                code, _, _ = self.run_main(*argv)
                self.assertNotEqual(code, 0)
                self.assertFalse(self.build.exists())

    def test_no_probe_without_option_help_or_prepare_only(self):
        probe = mock.Mock(side_effect=AssertionError("load probed"))
        with mock.patch.object(parallel, "sample_load", probe), \
                mock.patch.object(os, "getloadavg", probe):
            self.assertEqual(self.run_main("--help")[0], 0)
            self.assertFalse(self.build.exists())
            code, out, _ = self.run_main("--prepare-only", "--load-limit", "0.5", A, B)
            self.assertEqual(code, 0, out)
            self.assertEqual(list(self.signal.iterdir()), [])
            self.assertFalse(list(self.build.glob("*/parallel.*/*/logs/run.out")))
        self.assertIn("--load-limit", self.run_main("--help")[1])
        self.assertEqual(probe.call_count, 0)

    def test_omission_never_probes_and_keeps_the_ceiling(self):
        probe = mock.Mock(side_effect=AssertionError("load probed"))
        with mock.patch.object(parallel, "sample_load", probe):
            code, out, _ = self.run_main("--jobs", "2", A, B, C)
        self.assertEqual(code, 0, out)
        self.assertEqual(probe.call_count, 0)
        self.assertNotIn("load_limit", self.record())

    def test_sample_uses_the_five_minute_field(self):
        with mock.patch.object(os, "getloadavg", return_value=(9.0, 2.5, 7.0)):
            self.assertEqual(parallel.sample_load(), 2.5)
        for bad in (OSError("x"), AttributeError("x")):
            with mock.patch.object(os, "getloadavg", side_effect=bad):
                self.assertIsNone(parallel.sample_load())
        for value in ((1.0,), (1.0, float("nan"), 1.0), (1.0, float("inf"), 1.0), (1.0, -1.0, 1.0),
                      (1.0, None, 1.0)):
            with mock.patch.object(os, "getloadavg", return_value=value):
                self.assertIsNone(parallel.sample_load())

    def test_default_sampler_ignores_one_and_fifteen_minute_values(self):
        names = self.names(3)
        with mock.patch.object(os, "getloadavg", return_value=(99.0, 0.1, 99.0)):
            run = PoolHarness(self, names, 3, 1.0, None)
            self.assertTrue(run.until(lambda: len(run.started) == 3))
            run.finish()
        self.assertEqual(run.peak, 3)
        with mock.patch.object(os, "getloadavg", return_value=(0.1, 5.0, 0.1)):
            run = PoolHarness(self, names, 3, 1.0, None)
            self.assertTrue(run.until(lambda: len(run.started) == 2))
            run.settle()
            self.assertEqual(run.started, names[:2])
            run.finish()
        self.assertEqual(run.peak, 2)

    def test_pressure_and_recovery(self):
        names, load = self.names(5), Sampler(1.0)
        run = PoolHarness(self, names, 3, 1.0, load)
        self.assertTrue(run.until(lambda: run.started == names[:3]))
        run.settle()
        self.assertEqual(run.started, names[:3])
        load.value = 2.0
        run.release("f1")
        self.assertTrue(run.until(lambda: run.states()["f1"] == "accepted"))
        run.settle()
        self.assertEqual(run.started, names[:3])
        self.assertEqual(run.active, 2)
        load.value = 0.5
        self.assertTrue(run.until(lambda: run.started == names[:4]))
        self.assertEqual(run.active, 3)
        run.release("f2")
        self.assertTrue(run.until(lambda: run.started == names))
        run.finish()
        self.assertEqual(run.peak, 3)
        self.assertEqual(set(run.states().values()), {"accepted"})

    def test_sustained_pressure_is_fifo_and_peaks_below_ceiling(self):
        names = self.names(5)
        run = PoolHarness(self, names, 3, 1.0, Sampler(9.0))
        self.assertTrue(run.until(lambda: len(run.started) == 2))
        run.settle()
        self.assertEqual(run.started, names[:2])
        for done, count in (("f1", 3), ("f2", 4), ("f3", 5)):
            run.release(done)
            self.assertTrue(run.until(lambda: len(run.started) == count))
            self.assertEqual(run.started, names[:count])
        run.finish()
        self.assertFalse(run.thread.is_alive())
        self.assertEqual(run.peak, 2)
        self.assertEqual(set(run.states().values()), {"accepted"})

    def test_one_job_under_high_load_still_drains(self):
        names = self.names(3)
        run = PoolHarness(self, names, 1, 0.5, Sampler(50.0))
        self.assertTrue(run.until(lambda: run.started == names[:1]))
        run.settle()
        self.assertEqual(run.started, names[:1])
        run.release("f1", "f2", "f3")
        self.assertTrue(run.until(lambda: not run.thread.is_alive()))
        self.assertEqual(run.started, names)
        self.assertEqual(run.peak, 1)

    def test_measurement_failures_serialize_warn_once_and_recover(self):
        failures = (None, float("nan"), float("inf"), -1.0, "bad", RuntimeError("no sensor"))
        for value in failures:
            with self.subTest(value=repr(value)):
                names, load = self.names(3), Sampler(value)
                run = PoolHarness(self, names, 3, 1.0, load)
                self.assertTrue(run.until(lambda: run.started == names[:1]))
                run.settle()
                self.assertEqual(run.started, names[:1])
                self.assertGreater(load.calls, 1)
                load.value = 0.0
                self.assertTrue(run.until(lambda: run.started == names))
                self.assertEqual(run.active, 3)
                run.finish()
                self.assertEqual(run.out.getvalue().count("warning: load average"), 1)
                self.assertEqual(set(run.states().values()), {"accepted"})

    def test_waiting_is_bounded_not_spinning(self):
        load = Sampler(9.0)
        run = PoolHarness(self, self.names(3), 2, 1.0, load)
        self.assertTrue(run.until(lambda: len(run.started) == 1))
        time.sleep(1.0)
        calls = load.calls
        run.finish()
        self.assertLessEqual(calls, 12)

    def test_cancel_during_sampling_submits_nothing(self):
        cancel = threading.Event()

        def sample():
            cancel.set()
            return 0.0

        run = PoolHarness(self, self.names(3), 2, 1.0, sample, cancel=cancel)
        run.thread.join(10)
        self.assertFalse(run.thread.is_alive())
        self.assertEqual(run.started, [])

    def test_cancel_during_refill_stops_new_admissions(self):
        cancel, names = threading.Event(), self.names(4)
        calls = []

        def sample():
            calls.append(1)
            if len(calls) == 2:
                cancel.set()
            return 0.0

        run = PoolHarness(self, names, 3, 1.0, sample, cancel=cancel)
        run.thread.join(10)
        self.assertFalse(run.thread.is_alive())
        self.assertEqual(run.started, names[:1])
        self.assertEqual(run.record.state("f1"), "cancelled")
        self.assertEqual(run.record.state("f2"), "pending")

    def test_cancel_while_blocked_with_pending_work(self):
        names, load = self.names(4), Sampler(9.0)
        run = PoolHarness(self, names, 2, 1.0, load)
        self.assertTrue(run.until(lambda: len(run.started) == 1))
        run.cancel.set()
        run.thread.join(10)
        self.assertFalse(run.thread.is_alive())
        self.assertEqual(run.started, names[:1])
        self.assertEqual(run.record.state("f1"), "cancelled")
        self.assertEqual({run.record.state(n) for n in names[1:]}, {"pending"})

    def test_failure_keeps_siblings_and_pending_work(self):
        names = self.names(4)
        run = PoolHarness(self, names, 2, 1.0, Sampler(0.0), fail=["f1"])
        self.assertTrue(run.until(lambda: run.started == names[:2]))
        run.release("f1")
        self.assertTrue(run.until(lambda: run.started == names[:3]))
        run.release("f2")
        self.assertTrue(run.until(lambda: run.started == names))
        run.release("f3")
        run.settle()
        self.assertTrue(run.thread.is_alive())  # last blocked sibling is still drained
        run.release("f4")
        run.thread.join(10)
        self.assertFalse(run.thread.is_alive())
        self.assertEqual(run.started, names)
        self.assertEqual(run.states(), {"f1": "failed", "f2": "accepted", "f3": "accepted",
                                        "f4": "accepted"})

    def test_execute_with_limit_fails_closed_and_runs_each_once(self):
        os.environ["PT_FAIL"] = A
        with contextlib.redirect_stdout(io.StringIO()):
            code = parallel.execute([A, B, C], 3, False, self.source, load_limit=1.0,
                                    sample=Sampler(9.0))
        self.assertEqual(code, 1)
        data = self.record()
        self.assertEqual(data["load_limit"], 1.0)
        self.assertEqual([data["features"][n]["state"] for n in (A, B, C)],
                         ["failed", "accepted", "accepted"])
        for name in (A, B, C):
            self.assertEqual((self.signal / (name + ".count")).read_text(), "x\n")
        self.assertLessEqual(max(int(x) for x in (self.signal / "peak.log").read_text().split()), 2)

    def test_execute_cancel_reaps_child_and_starts_nothing_more(self):
        os.environ["PT_HANG"] = A
        cancel, result = threading.Event(), []

        def go():
            with contextlib.redirect_stdout(io.StringIO()):
                result.append(parallel.execute([A, B], 2, False, self.source, cancel,
                                               load_limit=1.0, sample=Sampler(9.0)))

        thread = threading.Thread(target=go)
        thread.start()
        start = self.signal / (A + ".start")
        deadline = time.monotonic() + 30
        while not start.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(start.exists())
        pid = int(start.read_text().split("\n")[1])
        cancel.set()
        thread.join(30)
        self.assertFalse(thread.is_alive())
        self.assertEqual(result, [1])
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        rows = self.record()["features"]
        self.assertEqual({r["state"] for r in rows.values()}, {"cancelled"})
        self.assertFalse((self.signal / (B + ".start")).exists())
        for row in rows.values():
            self.assertTrue((Path(row["logs"]) / "prepare.out").is_file())


if __name__ == "__main__":
    unittest.main()
