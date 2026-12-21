"""Offline controls for parallel.py. Fixtures are local Git repositories with a stub features.py.

No model, network, credential or real Riela is used.
"""
import contextlib
import hashlib
import io
import json
import os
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
        write(src / ".gitignore", ".raven\nignored.txt\n")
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


if __name__ == "__main__":
    unittest.main()
