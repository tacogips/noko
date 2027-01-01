"""Offline controls for the reviewed Google Docs upload evaluation route."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, call, patch

import formal
import formal_evidence as evidence

ROOT = Path(__file__).resolve().parents[2]
MODE_CASES = json.loads(Path(__file__).with_name("formal_mode_cases.json").read_text())
PROOF = "odin/connectors/googledocs/proofs/Upload.lean"
THEOREMS = ("done_is_whole", "again_in_order", "again_counts", "parts_bounded", "no_gap")
REASON = "Preserve Google Docs write_check proofs PROCESS_LIMIT for upload vector evaluation"
FLAGS = ["--stdout", "--seconds", "1800", "--reason", REASON]
ROWS = [f"{i} upload\n".encode() for i in range(360)]
TABLE = b"".join(ROWS)
WARNING = b"fixture warning\r\n\xff"
WRAPPER = "scripts/migration/formal.py"
CONSUMER = "tests/google_docs/write_check.py"

# These executable fixtures run only inside the synthetic checkout. Neither
# the Raven identity file nor any real prover, native binary or network is used.
PRODUCER = """\
import json
import os
from pathlib import Path
import signal
import sys

root = Path(os.environ["FIXTURE"])
kind, *args = sys.argv[1:]
with (root / "children.jsonl").open("a") as log:
    log.write(json.dumps([kind, args, os.getcwd(),
                          sys.stdin.buffer.read() == b"" if kind == "lean" else None]) + "\\n")
action = root / kind / "action"
if action.is_file():
    mode = action.read_text()
    if mode == "drift":
        Path(args[-1]).write_bytes(b"changed while running")
    elif mode == "interrupt":
        (root / "lean.pid").write_text(str(os.getpid()))
        os.kill(os.getppid(), signal.SIGTERM)
        signal.pause()
sys.stdout.buffer.write((root / kind / "stdout").read_bytes())
sys.stderr.buffer.write((root / kind / "stderr").read_bytes())
sys.exit(int((root / kind / "exit").read_text()))
"""


class DocsEvaluation(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        for path in (
            WRAPPER, CONSUMER, "tests/google_docs/check.py",
            "tests/connector_base/evidence.py", "tests/connector_base/server.py",
            "tests/provider_transport/loopback_tls/pki.py", "tests/parallel/pool.py",
            "scripts/migration/run_checks.py", "scripts/migration/run_workflow.py",
            "scripts/migration/formal_evidence.py", "scripts/migration/formal_toolhash.py",
            "scripts/migration/formal_transcripts.py",
        ):
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / path, target)
        self.source = self.write(PROOF, "".join(f"theorem {name}\n" for name in THEOREMS))
        self.imported = self.write("imports/Local.olean", b"original import")
        self.library = self.write("distribution/lib/lean/Init.olean", b"original library")
        self.lean = self.executable("distribution/bin/lean", 'exec "$FIXTURE_PYTHON" -B "$FIXTURE/producer.py" lean "$@"')
        self.vector = self.executable("vectors", 'exec "$FIXTURE_PYTHON" -B "$FIXTURE/producer.py" native "$@"')
        self.raven = self.write("raven/bin/raven", "fixture identity")
        self.revision = self.write("revision", "fixture-revision")
        self.executable("distribution/bin/git", 'exec /bin/cat "$FIXTURE/revision"')
        self.write("producer.py", PRODUCER)
        self.work = self.root / "run/proofs"
        self.work.mkdir(parents=True, mode=0o700)
        self.store = self.root / "evidence"
        self.env = {
            "HOME": str(self.root / "home"), "PATH": str(self.lean.parent), "LC_ALL": "C",
            "NOKO_FORMAL_RAVEN": str(self.raven), "NOKO_FORMAL_CACHE": str(self.store),
            "NOKO_CHECK_IN_SLOT": "1", "NOKO_CHECK_SLOTS": str(self.root / "slots"),
            "RAVEN_RUN_DIR": str(self.work.parent), "RAVEN_TOOL_LEAN": str(self.lean),
            "LEAN_PATH": str(self.imported.parent), "FIXTURE": str(self.root),
            "FIXTURE_PYTHON": sys.executable,
        }
        for kind in ("lean", "native"):
            self.write(f"{kind}/stdout", TABLE)
            self.write(f"{kind}/stderr", WARNING)
            self.write(f"{kind}/exit", "0")

    def write(self, path, data):
        path = self.root / path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data if isinstance(data, bytes) else data.encode())
        return path

    def executable(self, path, script):
        path = self.write(path, "#!/bin/sh\n" + script + "\n")
        path.chmod(0o700)
        return path

    @property
    def command(self):
        return ["lean", "--run", str(self.source)]

    def dispatch(self, *options, command=None, flags=FLAGS, cwd=None):
        return subprocess.run(
            [sys.executable, "-B", str(self.root / WRAPPER), *flags, *options,
             *(self.command if command is None else command)],
            cwd=cwd or self.work, env=self.env, stdin=subprocess.DEVNULL, capture_output=True, timeout=20,
        )

    def consume(self):
        return subprocess.run(
            [sys.executable, "-B", str(self.root / CONSUMER), "proofs", str(self.vector), str(self.work)],
            cwd=self.root, env=self.env, stdin=subprocess.DEVNULL, capture_output=True, timeout=20,
        )

    def events(self):
        path = self.root / "children.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def index(self):
        (index,) = self.store.glob("*.json")
        return index

    def origin(self):
        return evidence.origin(self.index(), self.store)

    def passed(self, result):
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, TABLE, WARNING), result.stderr)

    def refused(self, result, diagnostic):
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertIn(diagnostic, result.stderr)

    def test_closed_command_and_private_cwd(self):
        other = self.write("elsewhere/Upload.lean", "lookalike")
        source = str(self.source)
        route = b"limited to the reviewed vector producers"
        for command in (
            ["lean", "--run", PROOF], ["lean", "--run", source.replace("/proofs/", "/proofs/./")],
            ["lean", "--run", str(other)], ["lean", "--run", source, "--extra"],
            [str(self.lean), "--run", source],
        ):
            with self.subTest(command=command):
                self.refused(self.dispatch(command=command), route)
        self.refused(self.dispatch("--input", str(other)), route)
        for flags in (FLAGS[1:], [*FLAGS[:2], "179", *FLAGS[3:]], [*FLAGS[:-1], "different reason"]):
            self.refused(self.dispatch(flags=flags), b"reviewed streams, limit and reason")
        self.refused(self.dispatch(cwd=self.root), b"private proofs directory")
        other = self.root / "other"
        other.mkdir(mode=0o700)
        self.refused(self.dispatch(cwd=other), b"private proofs directory")
        self.work.chmod(0o755)
        self.refused(self.dispatch(), b"private proofs directory")
        self.work.chmod(0o700)
        target = self.source.rename(self.source.with_name("Original.lean"))
        self.source.symlink_to(target)
        self.refused(self.dispatch(), b"regular checkout Google Docs upload source")
        self.assertEqual(self.events(), [])

    def test_actual_dispatch_and_immutable_replay(self):
        # Interpreter startup can add settings to the supplied environment.
        # Hash the whole child environment without emitting any of its values.
        environment_digest = subprocess.run(
            [sys.executable, "-B", "-c",
             "import hashlib, json, os\n"
             "encoded = json.dumps(dict(os.environ), sort_keys=True, separators=(',', ':')).encode()\n"
             "print(hashlib.sha256(encoded).hexdigest())"],
            cwd=self.work, env=self.env, stdin=subprocess.DEVNULL,
            capture_output=True, check=True, timeout=20,
        ).stdout.decode("ascii").rstrip("\n")
        self.refused(self.dispatch("--reuse-only"), b"no verified evidence")
        self.passed(self.dispatch())
        first, attempt = self.origin()
        manifest = (attempt / "result.json").read_bytes()
        expected_argv = [str(self.lean), "--run", str(self.source)]
        inputs = first["inputs"]
        self.assertEqual((first["argv"], first["reason"], first["exit"], first["processExit"], first["cleanup"]),
                         (expected_argv, REASON, 0, 0, "complete"))
        self.assertEqual((inputs["argv"], inputs["cwd"], inputs["seconds"], inputs["stream"], inputs["stdin"]),
                         (self.command, str(self.work), 1800, "separate", "devnull"))
        self.assertEqual(inputs["tools"]["lean"]["invocation"], str(self.lean))
        self.assertEqual(inputs["environmentSha256"], environment_digest)
        self.assertEqual(first["products"], [])
        for channel, name, data in (("stdout", "output.log", TABLE), ("stderr", "stderr.log", WARNING)):
            path = attempt / name
            self.assertEqual(first["streams"][channel], evidence.describe(path))
            self.assertEqual(path.read_bytes(), data)
        self.passed(self.dispatch())
        self.passed(self.dispatch("--reuse-only"))
        self.assertEqual(self.origin(), (first, attempt))
        self.assertEqual((attempt / "result.json").read_bytes(), manifest)
        self.assertEqual(self.events(), [["lean", expected_argv[1:], str(self.work), True]])

    def test_dispatch_reports_execution_then_reuse(self):
        with contextlib.chdir(self.work), patch.object(formal, "ROOT", self.root), \
                patch.dict(os.environ, self.env, clear=True), \
                patch.object(formal, "report", side_effect=lambda row, reused=False: row["exit"]) as deliver:
            self.assertEqual(formal.main([*FLAGS, *self.command]), 0)
            self.assertEqual(formal.main([*FLAGS, *self.command]), 0)
        row, _ = self.origin()
        self.assertEqual(deliver.call_args_list, [call(row), call(row, True)])
        self.assertEqual(len(self.events()), 1)

    def test_delivery_rechecks_transcript_after_origin_lookup(self):
        self.passed(self.dispatch())
        row, attempt = self.origin()
        (attempt / "stderr.log").write_bytes(b"X" + WARNING[1:])
        out, err = Mock(buffer=io.BytesIO()), Mock(buffer=io.BytesIO())
        with patch.object(formal.sys, "stdout", out), patch.object(formal.sys, "stderr", err):
            with self.assertRaisesRegex(ValueError, "changed while reporting"):
                formal.report(row, True)
        self.assertEqual(err.buffer.getvalue(), b"")

    def test_fresh_modes_force_execution_and_invalid_modes_fail_closed(self):
        self.passed(self.dispatch())
        index = self.index()
        original = index.read_bytes()
        self.passed(self.dispatch("--always-run"))
        self.assertEqual(index.read_bytes(), original)
        self.refused(self.dispatch("--always-run", "--reuse-only"), b"requires an individual, reusable check")
        for env in ({"ODIN_CHECK_RELEASE": "1"}, {"RAVEN_VERIFY_FRESH": "1"}, {"CI": "true"},
                    {"GITHUB_ACTIONS": "1"}):
            with self.subTest(env=env), patch.dict(self.env, env):
                self.passed(self.dispatch())
                self.refused(self.dispatch("--reuse-only"), b"no verified evidence")
                self.passed(self.dispatch())
        invalid_modes = [value for value, expected in MODE_CASES["expectations"] if expected is None]
        self.assertTrue(invalid_modes, "formal mode fixture must include an invalid release value")
        invalid_environments = [{"ODIN_CHECK_RELEASE": value} for value in invalid_modes]
        invalid_environments.append({"RAVEN_VERIFY_FRESH": "maybe"})
        for env in invalid_environments:
            with self.subTest(env=env), patch.dict(self.env, env):
                self.refused(self.dispatch(), b"invalid formal freshness or Odin check mode")
        self.assertEqual(len(self.events()), 10)

    def test_changed_inputs_miss(self):
        self.passed(self.dispatch())
        for path in (self.source, self.imported, self.library, self.lean, self.revision,
                     self.root / WRAPPER, self.root / "scripts/migration/formal_transcripts.py", self.raven):
            with self.subTest(path=path):
                before = path.read_bytes()
                path.write_bytes(before + b"\n# changed\n")
                try:
                    self.refused(self.dispatch("--reuse-only"), b"no verified evidence")
                finally:
                    path.write_bytes(before)
        with patch.dict(self.env, DOCS_TEST_ARBITRARY_SETTING="new"):
            self.refused(self.dispatch("--reuse-only"), b"no verified evidence")
        alternate = self.root / "other/proofs"
        alternate.mkdir(parents=True, mode=0o700)
        with patch.dict(self.env, RAVEN_RUN_DIR=str(alternate.parent)):
            self.refused(self.dispatch("--reuse-only", cwd=alternate), b"no verified evidence")
        del self.env["RAVEN_RUN_DIR"]
        self.passed(self.dispatch(cwd=alternate))
        self.assertEqual(len(self.events()), 2)

    def test_missing_or_conflicting_tool_cannot_reuse(self):
        self.passed(self.dispatch())
        other = self.executable("other/bin/lean", "exit 99")
        for tool in (other, other.with_name("absent")):
            with self.subTest(tool=tool), patch.dict(self.env, RAVEN_TOOL_LEAN=str(tool)):
                self.refused(self.dispatch("--reuse-only"), b"configured Lean differs")
        with patch.dict(self.env, LEAN_SYSROOT=str(other.parent.parent)):
            self.refused(self.dispatch("--reuse-only"), b"LEAN_SYSROOT differs")
        self.library.unlink()
        self.library.parent.rmdir()
        self.refused(self.dispatch("--reuse-only"), b"installed library for the PATH Lean")
        self.lean.unlink()
        self.refused(self.dispatch("--reuse-only"), b"pinned Lean executable is unavailable")
        self.assertEqual(len(self.events()), 1)

    def test_rejects_missing_or_tampered_manifest_and_either_stream(self):
        self.passed(self.dispatch())
        for filename in ("result.json", "output.log", "stderr.log"):
            _, attempt = self.origin()
            path = attempt / filename
            original = path.read_bytes()
            with self.subTest(filename=filename, damage="missing"):
                path.unlink()
                self.refused(self.dispatch("--reuse-only"), b"no verified evidence")
            with self.subTest(filename=filename, damage="same length"):
                path.write_bytes(bytes([original[0] ^ 1]) + original[1:])
                self.refused(self.dispatch("--reuse-only"), b"no verified evidence")
            path.write_bytes(original)
        row, attempt = self.origin()
        (attempt / "result.json").unlink()
        row["cleanup"] = "no completed verdict"
        evidence.write(attempt / "result.json", row)
        evidence.write(self.index(), {"manifest": evidence.describe(attempt / "result.json")}, replace=True)
        self.refused(self.dispatch("--reuse-only"), b"no verified evidence")
        self.passed(self.dispatch())
        self.assertNotEqual(self.origin()[1], attempt)
        self.assertEqual(len(self.events()), 2)

    def test_forged_historic_docs_entry_cannot_replay(self):
        self.passed(self.dispatch())
        row, attempt = self.origin()
        previous = dict(row["inputs"])
        previous["drivers"] = dict(previous["drivers"])
        del previous["drivers"]["formal_transcripts.py"]
        previous["drivers"]["formal.py"] = formal.transcripts.OLD_DRIVER
        key = evidence.key(previous)
        forged = self.store / (key[:12] + ".forged")
        forged.mkdir(mode=0o700)
        (forged / "output.log").write_bytes(TABLE)
        (forged / "stderr.log").write_bytes(WARNING)
        row.update(key=key, inputs=previous,
                   streams={"stdout": evidence.describe(forged / "output.log"),
                            "stderr": evidence.describe(forged / "stderr.log")})
        evidence.write(forged / "result.json", row)
        self.index().unlink()
        evidence.write(self.store / f"{key}.json", {"manifest": evidence.describe(forged / "result.json")})
        self.refused(self.dispatch("--reuse-only"), b"no verified evidence")
        self.assertEqual(len(self.events()), 1)

    def test_drift_and_interruption_do_not_publish_a_pass(self):
        source = self.source.read_bytes()
        action = self.write("lean/action", "drift")
        result = self.dispatch()
        self.assertEqual(result.returncode, 1)
        (manifest,) = self.store.glob("*/result.json")
        self.assertEqual(evidence.read(manifest)["result"], "changed inputs")
        self.assertEqual(list(self.store.glob("*.json")), [])
        self.source.write_bytes(source)
        action.write_text("interrupt")
        result = self.dispatch()
        self.assertEqual(result.returncode, 128 + signal.SIGTERM)
        rows = [evidence.read(path) for path in self.store.glob("*/result.json")]
        self.assertCountEqual([row["result"] for row in rows], ["changed inputs", "interrupted"])
        self.assertEqual(list(self.store.glob("*.json")), [])
        self.assertEqual(len(self.events()), 2)
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.root / "lean.pid").read_text()), 0)

    def test_checks_theorems_and_new_directory_before_children(self):
        self.refused(self.consume(), b"FileExistsError")
        self.work.rmdir()
        self.source.write_text("theorem done_is_whole")
        self.refused(self.consume(), b"the theorem again_in_order is missing")
        self.assertEqual(self.events(), [])

    def test_consumer_keeps_living_native_comparison_on_a_warm_model(self):
        self.passed(self.dispatch())
        self.work.rmdir()
        result = self.consume()
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"360 vectors agree\n", b""))
        self.assertEqual(self.work.stat().st_mode & 0o777, 0o700)
        self.write("native/stdout", b"".join(ROWS[:-1]) + b"wrong\n")
        self.work.rmdir()
        self.refused(self.consume(), b"row 359")
        self.assertEqual(self.events(), [
            ["lean", self.command[1:], str(self.work), True],
            ["native", [], str(self.work), None], ["native", [], str(self.work), None],
        ])

    def test_consumer_refuses_row_count_order_and_bytes_on_either_side(self):
        for index, (kind, data, diagnostic) in enumerate((
            ("lean", b"".join(ROWS[:-1]), b"rows of the model"),
            ("lean", TABLE + ROWS[-1], b"rows of the model"),
            ("native", b"".join(ROWS[:-1]), b"rows of the program"),
            ("native", TABLE + ROWS[-1], b"rows of the program"),
            ("native", ROWS[1] + ROWS[0] + b"".join(ROWS[2:]), b"row 0"),
            ("native", TABLE.replace(b"\n", b"\r\n"), b"the tables"),
            ("native", TABLE[:-1], b"the tables"),
        )):
            with self.subTest(kind=kind, diagnostic=diagnostic):
                self.work = self.root / f"case-{index}/proofs"
                self.env["RAVEN_RUN_DIR"] = str(self.work.parent)
                path = self.write(f"{kind}/stdout", data)
                self.refused(self.consume(), diagnostic)
                path.write_bytes(TABLE)

    def test_consumer_refuses_plausible_stdout_from_failed_children(self):
        self.work.rmdir()
        lean_exit = self.write("lean/exit", "13")
        self.refused(self.consume(), b"exit status 13")
        self.assertEqual([event[0] for event in self.events()], ["lean"])
        lean_exit.write_text("0")
        self.write("native/exit", "14")
        self.work.rmdir()
        self.refused(self.consume(), b"exit status 14")
        self.assertEqual([event[0] for event in self.events()], ["lean", "lean", "native"])

    def test_wrapper_argv_and_cleanup_on_timeout_or_interruption(self):
        suite = self.root / "tests/google_docs"
        # Use the search path of a fresh script from the consumer directory.
        # check.py appends its own fixture paths after the interpreter's paths.
        probe = self.write("tests/google_docs/script_path.py",
                           "import json, sys\nprint(json.dumps(sys.path))\n")
        script_path = json.loads(subprocess.run(
            [sys.executable, "-B", str(probe)],
            cwd=self.root, env=self.env, stdin=subprocess.DEVNULL,
            capture_output=True, check=True, timeout=20,
        ).stdout)
        with patch.object(sys, "path", script_path), patch.dict(sys.modules):
            for name in ("check", "evidence", "pki", "server"):
                sys.modules.pop(name, None)
            spec = importlib.util.spec_from_file_location("docs_write_fixture", suite / "write_check.py")
            consumer = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(consumer)
        for error in (subprocess.TimeoutExpired("wrapper", 1800), KeyboardInterrupt()):
            with self.subTest(error=type(error).__name__):
                process = Mock()
                process.__enter__ = Mock(return_value=process)
                process.__exit__ = Mock(return_value=False)
                process.communicate.side_effect = [error, (b"", WARNING)]
                with patch.object(consumer.subprocess, "Popen", return_value=process) as launch:
                    with self.assertRaises(type(error)):
                        consumer._upload_model(self.work)
                launch.assert_called_once_with(
                    [sys.executable, "-B", str(self.root / WRAPPER), *FLAGS, *self.command],
                    cwd=self.work, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                self.assertEqual(process.method_calls, [call.communicate(timeout=1800), call.terminate(),
                                                        call.communicate()])


class DocsIsolation(unittest.TestCase):
    def test_legacy_evaluation_registrations_remain_exact(self):
        with tempfile.TemporaryDirectory() as scratch, patch.dict(os.environ, RAVEN_RUN_DIR=scratch):
            path = str(Path(scratch) / "vectors/Vectors.lean")
            gmail = "odin/connectors/gmailwrite/proofs/Upload.lean"
            with patch.object(formal.shutil, "which", return_value="/test/lean"):
                self.assertEqual(formal.eval_command(["lean", "--run", gmail], []),
                                 (Path(gmail), "/test/lean", False))
            for inputs in (
                ("odin/runstore/proofs/PromptReceipt.lean", "odin/runstore/proofs/PromptVectors.lean.in"),
                ("odin/runhost/proofs/PromptTurns.lean", "odin/runhost/proofs/PromptTurnsVectors.lean.in"),
            ):
                extra = list(map(Path, inputs))
                self.assertEqual(formal.eval_command(["/test/lean", path], extra),
                                 (Path(path), "/test/lean", True))
                with self.assertRaises(ValueError):
                    formal.eval_command(["/test/lean", path], extra[::-1])

    def test_prior_inputs_refuses_docs_without_disabling_legacy_diagnostics(self):
        old = {"version": 3, "drivers": {"formal.py": formal.transcripts.CURRENT_DRIVER,
                "formal_transcripts.py": evidence.digest(Path(formal.transcripts.__file__))}}
        docs = dict(old, argv=["lean", "--run", str(ROOT / PROOF)])
        self.assertIsNone(formal.transcripts.prior_inputs(docs))
        with contextlib.redirect_stderr(io.StringIO()) as output:
            row = {"streams": {"stdout": {"path": "/fixture/output.log"}}}
            self.assertIs(formal.transcripts.previous_pass(
                ROOT, old, None, False, lambda *_: row, None), row)
        self.assertIn("reused verified input ", output.getvalue())
