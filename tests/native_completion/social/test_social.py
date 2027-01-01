"""Offline controls for the social matrix, build custody and peer dispatch."""
from collections import Counter, deque
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import signal
import ssl
import subprocess
import sys
import tempfile
from threading import Lock
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402

SUPPORT = HERE.relative_to(ROOT)
MATRIX = json.loads((HERE / "matrix.json").read_text())
X_TLS = "odin/connectors/soceffects/processing_tls_fixture.py"
X_READER = "odin/connectors/x/reader_probe/probe.py"
OLD_X_READER_SHA256 = "947283af9f6f69b753d56353b2b36bf4dd953b2a0e83b184ea119015fffb69e7"
X_EXECUTION_TLS = "odin/connectors/x/execution_tls_fixture.py"
X_SUITE = "tests/socialnative/x"
X_PROBE = f"{X_SUITE}/probe.py"
X_DRIVER_CONTROLS = tuple(f"{X_SUITE}/{name}.py" for name in (
    "attached_cases", "probe_framing_test", "writer_workspace_test",
    "driver_directory_descriptor_test", "race_harness_test",
))
X_OFFLINE_CONTROLS = tuple(f"{X_SUITE}/{name}.py" for name in (
    "race_abi_test", "race_oracle_test", "race_bridge_inspection_test",
))
X_FLAGS = ("-define:NOKO_X_RACE_AUDIT=true", "-define:NOKO_X_ATTACHED_JOURNAL_FIXTURE=true")
X_EXECUTION_FLAG = "-define:NOKO_X_EXECUTION_TLS_TEST=true"
X_SCENARIOS = (
    ("repost", "x.x_execution_tls_repost_reopens_without_actor"),
    ("durability", "x.x_execution_tls_contender_and_durable_reopen"),
    ("validation", "x.x_execution_tls_validation_reports_zero_phases"),
    ("posts", "x.x_execution_tls_flat_posts_coverage_controls"),
    ("collection-owner", "x.x_collection_owner_tls_real_turns"),
    ("collection-owner-subject", "x.x_collection_owner_tls_subject_refusal"),
    ("posts-decoder-coverage", "x.x_execution_tls_posts_decoder_coverage"),
)
IG_TLS = "odin/connectors/instagram/tests/offline.py"
X_TEST = "soc_effects.x_processing_tls_sends_suffix_only_after_live_resolution"
READER_TEST = "reader_probe.reader_probe_installs_and_binds_reader_policy"
IG_TESTS = (
    "main.instagram_direct_vocabulary",
    "main.instagram_private_signed_imports_and_lease",
    "main.instagram_private_webhook_challenge_and_decode",
    "main.instagram_private_feature_binding",
    "main.instagram_private_upload_continuation",
    "main.instagram_private_upload_range_boundaries",
)


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


coverage = load("social_coverage", HERE / "coverage.py")
builds = load("social_builds", HERE / "builds.py")
instagram = load("social_instagram", HERE / "instagram_tls.py")
reader = load("reader_probe", ROOT / X_READER)
x_race_report = load("social_x_race_report", HERE / "x_race_report.py")
x_decoder_tls = load("social_x_decoder_tls", HERE / "x_decoder_tls.py")


def race_receipts(digest, *, settlement_stage="settlement-terminals"):
    for sample in ("unrestricted", *(f"{case}-{role}" for case in x_race_report.PAIR_CONTROLS for role in (1, 2))):
        for stage in ("binding", "peer-observation", "prediction", "historical_headers",
                      "historical_wire", "terminals"):
            yield {"sample": sample, "stage": stage, "binary_sha256": digest,
                   "value": {}, "any": True, "passed": True}
        # RaceCoordinator.settle emits one row for both independently reopened readers.
        terminal = dict(returncode=0, error=None, header="0 Complete 1 true", stdout_bytes=91, stderr_bytes=0)
        yield dict(sample=sample, stage=settlement_stage, status=terminal, reapply=terminal,
                   predictions=[
                       dict(cause=cause, header=terminal["header"], phase=1,
                            selected=False, frame=True, issued_overlap=False)
                       for cause in ("status-verified-receipt", "verified-receipt")
                   ])
    for sample in x_race_report.FAULTS:
        for stage in ("prediction", "terminal"):
            yield dict(sample=sample, stage=stage, value={})
    for _ in range(6):
        yield dict(sample="historical-predicates", stage="control")
    yield dict(sample="xdiag-safe4", stage="frozen-negative")
    yield dict(sample="xdiag-attach1", stage="historical-reference")


def report(names):
    lines = [f"Test #{i} {name} changed state to Successful." for i, name in enumerate(names)]
    count = len(names)
    summary = ("1 test", "The test was") if count == 1 else (f"{count} tests", "All tests were")
    return "\n".join([*lines, f"Finished {summary[0]} in 1ms. {summary[1]} successful.", ""])


class PeerControls(unittest.TestCase):
    def test_pinned_inventory_and_real_peer_sources(self):
        for name, digest in MATRIX["sha256"].items():
            with self.subTest(name=name):
                self.assertEqual(hashlib.sha256((ROOT / name).read_bytes()).hexdigest(), digest)

    def reader_request(self, payload, write, *, status=200):
        peer = object.__new__(reader.Peer)
        peer.server = SimpleNamespace(lock=Lock(), seen=[], replies=deque([(status, payload)]))
        peer.command = "GET"
        peer.path = "/2/tweets/sample/stream"
        peer.headers = {"Host": "api.x.com", "Authorization": "Bearer synthetic-reader"}
        peer.wfile = SimpleNamespace(write=write)
        peer.send_response = Mock()
        peer.send_header = Mock()
        peer.end_headers = Mock()
        return peer

    def check_reader_response(self, peer, status, body_header):
        self.assertEqual(peer.protocol_version, "HTTP/1.1")
        self.assertTrue(peer.close_connection)
        self.assertFalse(peer.server.replies)
        self.assertEqual(peer.server.seen, [
            ("GET", "api.x.com", "/2/tweets/sample/stream", "Bearer synthetic-reader"),
        ])
        peer.send_response.assert_called_once_with(status)
        self.assertEqual(peer.send_header.call_args_list, [call("Connection", "close"), call(*body_header)])
        peer.end_headers.assert_called_once_with()

    def check_reader_chunks(self, payload, expected, chunks_per_write):
        offset = writes = encoded_bytes = 0
        sizes = Counter()
        ended = False

        def write(data):
            nonlocal offset, writes, encoded_bytes, ended
            if ended:
                self.fail("output after the chunk terminator")
            if offset == len(expected):
                self.assertEqual(data, b"0\r\n\r\n")
                ended = True
            else:
                count = min(chunks_per_write, len(expected) - offset)
                if (len(data) != 6 * count
                        or data[0::6] != b"1" * count
                        or data[1::6] != b"\r" * count
                        or data[2::6] != b"\n" * count
                        or data[3::6] != expected[offset:offset + count]
                        or data[4::6] != b"\r" * count
                        or data[5::6] != b"\n" * count):
                    self.fail(f"unexpected chunk encoding or write boundary at byte {offset}")
                offset += count
            writes += 1
            encoded_bytes += len(data)
            sizes[len(data)] += 1
            return len(data)

        peer = self.reader_request(payload, write)
        peer.do_GET()
        self.check_reader_response(peer, 200, ("Transfer-Encoding", "chunked"))
        self.assertEqual(offset, len(expected))
        self.assertTrue(ended)
        return writes, encoded_bytes, sizes

    def test_reader_batches_only_the_oversized_fixture_with_exact_one_byte_chunks(self):
        expected = b'{"data":{"id":"99","text":"' + b"x" * (1 << 20) + b'"}}\n'
        self.assertEqual(len(expected), 1048607)
        self.assertEqual(reader._OVERSIZED_LINE, expected)
        self.assertEqual(self.check_reader_chunks(reader._OVERSIZED_LINE, expected, 1024),
                         (1026, 6291647, {6144: 1024, 186: 1, 5: 1}))

        equal_copy = bytes(bytearray(expected))
        self.assertIsNot(equal_copy, reader._OVERSIZED_LINE)
        self.assertEqual(self.check_reader_chunks(equal_copy, expected, 1),
                         (1048608, 6291647, {6: 1048607, 5: 1}))

    def test_reader_keeps_small_stream_writes_separate(self):
        selected = '{"data":{"id":"43","text":"é","hidden":"private"}}'.encode()
        for name, payload in (
            ("fragment", b'{"data":{"id":"42","text":"'),
            ("CRLF selection", b"\r\n" + selected + b"\r\n"),
            ("closed", selected + b"\n"),
            ("cancelled", (selected + b"\n") * 2),
            ("blank", b"\n"),
            ("saved", selected + b"\n"),
        ):
            with self.subTest(name=name):
                count = len(payload)
                self.assertEqual(self.check_reader_chunks(payload, payload, 1),
                                 (count + 1, 6 * count + 5, {6: count, 5: 1}))

    def test_reader_keeps_nonbytes_json_and_content_length(self):
        data = b'{"title": "not authorized"}'
        write = Mock(return_value=len(data))
        peer = self.reader_request({"title": "not authorized"}, write, status=403)
        peer.do_GET()
        self.check_reader_response(peer, 403, ("Content-Length", str(len(data))))
        write.assert_called_once_with(data)

    def test_reader_disconnects_stop_output_in_both_paths(self):
        for payload, size in ((reader._OVERSIZED_LINE, 6144), (b"abc", 6)):
            for disconnect in (BrokenPipeError, ConnectionResetError, ssl.SSLError):
                with self.subTest(size=size, disconnect=disconnect):
                    write = Mock(side_effect=[size, disconnect("fixture disconnect")])
                    peer = self.reader_request(payload, write)
                    peer.do_GET()
                    self.check_reader_response(peer, 200, ("Transfer-Encoding", "chunked"))
                    self.assertEqual([len(args[0]) for args, _ in write.call_args_list], [size, size])

    def test_reader_grouped_short_writes_and_unrelated_errors_escape(self):
        for outcome in (6143, OSError("fixture writer failure")):
            with self.subTest(outcome=outcome):
                write = Mock(side_effect=[6144, outcome])
                peer = self.reader_request(reader._OVERSIZED_LINE, write)
                with self.assertRaises(OSError) as caught:
                    peer.do_GET()
                self.assertIs(type(caught.exception), OSError)
                if isinstance(outcome, OSError):
                    self.assertIs(caught.exception, outcome)
                self.assertEqual([len(args[0]) for args, _ in write.call_args_list], [6144, 6144])

    def test_reader_pin_rejects_stale_matrix_and_one_byte_drift_at_plan_and_complete(self):
        with tempfile.TemporaryDirectory(prefix="social-reader-pin-") as directory:
            root = Path(directory)
            support = root / SUPPORT
            for name in (*MATRIX["sha256"], SUPPORT / "coverage.py", SUPPORT / "matrix.json",
                         "tests/native_tests.py", "scripts/check_modes.py"):
                target = root / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / name, target)

            evidence = root / "evidence"
            logs = evidence / "logs"
            logs.mkdir(parents=True)
            log = logs / "frozen-discovery.log"
            log.write_text("offline fixture\n\nExit status: 0\n")
            for name, contents in {
                "planned-cases": "frozen-discovery\n",
                "dispatch.tsv": "frozen-discovery\tfrozen-discovery\n",
                "planned-selections.tsv": "",
                "build-plan.json": '{"labels": {}, "builds": {}}',
                "cases.tsv": "case\texit\nfrozen-discovery\t0\n",
                "selections.tsv": "",
                "commands.tsv": f"command\texit\tlog\nfrozen-discovery\t0\t{log}\n",
            }.items():
                (evidence / name).write_text(contents)

            def check_coverage(status, stderr=""):
                for stage in ("plan", "complete"):
                    with self.subTest(stage=stage):
                        result = subprocess.run(
                            [sys.executable, "-IB", support / "coverage.py",
                             stage, evidence, "none", "frozen-discovery"],
                            cwd=root, env={"LC_ALL": "C"}, stdin=subprocess.DEVNULL,
                            capture_output=True, text=True, timeout=15, check=False,
                        )
                        self.assertEqual((result.returncode, result.stdout, result.stderr),
                                         (status, "", stderr))

            matrix = support / "matrix.json"
            current_matrix = matrix.read_bytes()
            digest = MATRIX["sha256"][X_READER].encode("ascii")
            self.assertNotEqual(digest, OLD_X_READER_SHA256.encode("ascii"))
            self.assertEqual(current_matrix.count(digest), 1)
            probe = root / X_READER
            current_probe = probe.read_bytes()
            self.assertTrue(current_probe.endswith(b"\n"))
            diagnostic = f"Social coverage: social control input differs: {X_READER}\n"
            check_coverage(0)
            matrix.write_bytes(current_matrix.replace(digest, OLD_X_READER_SHA256.encode("ascii"), 1))
            check_coverage(1, diagnostic)
            matrix.write_bytes(current_matrix)
            probe.write_bytes(current_probe[:-1] + b" ")
            check_coverage(1, diagnostic)
            probe.write_bytes(current_probe)
            check_coverage(0)

    def test_x_race_report_rejects_leaks_wrong_image_and_missing_or_late_prediction(self):
        with tempfile.TemporaryDirectory() as directory:
            binary, evidence = (Path(directory) / name for name in ("driver", "race.jsonl"))
            binary.write_bytes(b"recording executable")
            rows = list(race_receipts(hashlib.sha256(binary.read_bytes()).hexdigest()))
            for mutation in ("valid", "canary", "different driver", "missing", "late", "nonprivate"):
                with self.subTest(mutation=mutation):
                    candidate = [dict(row) for row in rows]
                    if mutation == "canary":
                        candidate[0]["leaked"] = "provider-only-canary"
                    if mutation == "different driver":
                        candidate[0]["binary_sha256"] = "0" * 64
                    if mutation == "missing":
                        del candidate[2]
                    if mutation == "late":
                        candidate[2], candidate[3] = candidate[3], candidate[2]
                    evidence.write_text("".join(json.dumps(row) + "\n" for row in candidate))
                    evidence.chmod(0o644 if mutation == "nonprivate" else 0o600)
                    if mutation == "valid":
                        x_race_report.check_report(binary, evidence)
                    else:
                        with self.assertRaises(ValueError):
                            x_race_report.check_report(binary, evidence)

    def test_x_race_report_requires_one_current_settlement_receipt_after_prediction(self):
        with tempfile.TemporaryDirectory() as directory:
            binary, evidence = (Path(directory) / name for name in ("driver", "race.jsonl"))
            binary.write_bytes(b"recording executable")
            rows = list(race_receipts(hashlib.sha256(binary.read_bytes()).hexdigest()))
            position = next(i for i, row in enumerate(rows) if row["stage"] == "settlement-terminals")
            settlement = rows[position]
            candidates = {
                "native": rows,
                "stale spelling": [*rows[:position], dict(settlement, stage="settlement_terminals"),
                                   *rows[position + 1:]],
                "missing": rows[:position] + rows[position + 1:],
                "duplicate": [*rows, settlement],
                "before prediction": [settlement, *rows[:position], *rows[position + 1:]],
            }
            for name, candidate in candidates.items():
                with self.subTest(name=name):
                    evidence.write_text("".join(json.dumps(row) + "\n" for row in candidate))
                    evidence.chmod(0o600)
                    if name == "native":
                        x_race_report.check_report(binary, evidence)
                    else:
                        message = "before its prediction" if name == "before prediction" else "coverage differs"
                        with self.assertRaisesRegex(ValueError, message):
                            x_race_report.check_report(binary, evidence)

    def test_reader_redacts_untrusted_child_diagnostics(self):
        secret = "SYNTHETIC-DO-NOT-FORWARD"
        for stderr, detail in (
            ("fixture auth open 12\n", " during auth open (auth.Status 12)"),
            ("fixture auth login 0", " during auth login (auth.Status 0)"),
            (f"fixture auth open {secret}", ""),
            (f"fixture auth open 2\n{secret}", ""),
            (f"{secret}\nfixture auth open 2", ""),
            ("fixture auth login 1111", ""),
            ("fixture auth other 4", ""),
        ):
            with self.subTest(stderr=stderr):
                failure = subprocess.CalledProcessError(1, [secret], output=secret, stderr=stderr)
                with patch.object(reader.subprocess, "run", side_effect=failure) as run:
                    with self.assertRaises(AssertionError) as caught:
                        reader.exercise(secret, secret, secret, SimpleNamespace(server_port=4321))
                self.assertEqual(str(caught.exception), "reader fixture setup exited 1" + detail)
                self.assertTrue(caught.exception.__suppress_context__)
                self.assertEqual(run.call_args.kwargs["timeout"], 15)
        with patch.object(reader.subprocess, "run", side_effect=subprocess.TimeoutExpired([secret], 15)):
            with self.assertRaisesRegex(AssertionError, r"^reader fixture setup exceeded 15 seconds$"):
                reader.exercise(secret, secret, secret, SimpleNamespace(server_port=4321))

    def test_instagram_requires_clean_report_and_peer_exit(self):
        good = report(IG_TESTS)
        arguments = ["/private scratch", "/path to/odin", "/path to/python", ",".join(IG_TESTS), "-debug", "-o:none"]
        for output, status, success in (
            (good, 0, True), ("", 0, False), (good, 4, False),
            (good.replace(IG_TESTS[0], "main.unrelated"), 0, False),
            (good.replace(IG_TESTS[0], IG_TESTS[1]), 0, False),
            (good.replace("All tests were successful.", "1 test failed."), 0, False),
        ):
            with self.subTest(status=status, output=output):
                done = subprocess.CompletedProcess([], status, output.encode())
                with patch.object(instagram.subprocess, "run", return_value=done) as run, contextlib.redirect_stdout(io.StringIO()):
                    if success:
                        instagram.main(arguments)
                    else:
                        with self.assertRaises(instagram.Rejected):
                            instagram.main(arguments)
                self.assertEqual(run.call_args.args[0], [
                    "/path to/python", "-B", IG_TLS, "/private scratch", "/path to/odin",
                    "-debug", "-o:none", "-define:ODIN_TEST_LOG_STATE_CHANGES=true",
                ])


class BuildControls(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="social builds ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        (self.root / "bin").mkdir()
        (self.root / "logs").mkdir()
        (self.root / "commands.tsv").write_text("command\texit\tlog\n")
        self.package = self.root / "package"
        self.package.mkdir()
        self.recipe = ["build", str(self.package), "-o:none"]
        self.owner = builds.Builds(self.root, "/fake Odin", "/cli", "/worker")
        self.inputs = self.root / "prepared.a"
        self.inputs.write_bytes(b"archive")
        mock = patch.object(self.owner, "inputs", side_effect=lambda: builds.file_identity(self.inputs))
        mock.start()
        self.addCleanup(mock.stop)

    def prepare(self):
        self.owner.register("first", self.recipe)
        self.owner.register("second", self.recipe)
        self.owner.seal()

    @staticmethod
    def successful_build(argv, **_options):
        output = Path(argv[-1].removeprefix("-out:"))
        output.write_text("#!/bin/sh\nexit 0\n")
        output.chmod(0o700)
        return subprocess.CompletedProcess(argv, 0)

    def test_one_producer_for_exact_recipe_and_distinct_optimization(self):
        self.owner.register("first", self.recipe)
        self.owner.register("second", self.recipe)
        with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": "1"}):
            optimized = [*self.recipe[:-1], check_modes.tool()]
        self.owner.register("optimized", optimized)
        self.owner.seal()
        with patch.object(builds.subprocess, "run", side_effect=self.successful_build) as compiler, contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(self.owner.use("first", self.recipe), 0)
            self.assertEqual(self.owner.use("second", self.recipe), 0)
            self.assertEqual(self.owner.use("optimized", optimized), 0)
            self.owner.complete()
        self.assertEqual(compiler.call_count, 2)
        self.assertEqual(output.getvalue().splitlines(), [
            str(self.root / "bin/first"), str(self.root / "bin/first"), str(self.root / "bin/optimized"),
        ])

    def test_failed_or_partial_producer_is_never_retried(self):
        for exit_code, emit in ((9, True), (0, False), (-signal.SIGTERM, True)):
            with self.subTest(exit_code=exit_code, emit=emit):
                # Each subtest models a new invocation with an empty bin and logs.
                self.owner.plan.unlink(missing_ok=True)
                (self.root / "logs/first-build.log").unlink(missing_ok=True)
                self.prepare()

                def fail(argv, **options):
                    if emit:
                        self.successful_build(argv, **options)
                    return subprocess.CompletedProcess(argv, exit_code)

                with patch.object(builds.subprocess, "run", side_effect=fail) as compiler:
                    self.assertNotEqual(self.owner.use("first", self.recipe), 0)
                    self.assertNotEqual(self.owner.use("second", self.recipe), 0)
                self.assertEqual(compiler.call_count, 1)
                self.assertFalse((self.root / "bin/first").exists())
                with self.assertRaises(ValueError):
                    self.owner.complete()

    def test_input_drift_invalidates_restored_inputs_and_published_output(self):
        self.prepare()
        with patch.object(builds.subprocess, "run", side_effect=self.successful_build) as compiler:
            self.assertEqual(self.owner.use("first", self.recipe), 0)
            original = self.inputs.read_bytes()
            self.inputs.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "input drift"):
                self.owner.use("second", self.recipe)
            self.inputs.write_bytes(original)
            with self.assertRaisesRegex(ValueError, "already invalidated"):
                self.owner.complete()
        self.assertEqual(compiler.call_count, 1)

    def test_replaced_artifact_refused_before_reuse_and_at_completion(self):
        self.prepare()
        with patch.object(builds.subprocess, "run", side_effect=self.successful_build):
            self.assertEqual(self.owner.use("first", self.recipe), 0)
        output = self.root / "bin/first"
        backup = output.with_name("same-bytes")
        shutil.copy2(output, backup)
        os.replace(backup, output)
        with self.assertRaisesRegex(ValueError, "executable drift"):
            self.owner.use("second", self.recipe)
        with self.assertRaisesRegex(ValueError, "already invalidated"):
            self.owner.complete()


PEERS = (
    "tests/soceffects/probe.py", X_PROBE, *X_DRIVER_CONTROLS, *X_OFFLINE_CONTROLS, X_EXECUTION_TLS, X_READER,
    "tests/socialnative/youtube/probe.py", "tests/socialnative/thread/thread_probe.py",
    "tests/socialnative/thread/thread_cli.py", str(SUPPORT / "thread_refusals.py"),
    "tests/socialnative/instagram/probe.py", "tests/socialnative/tiktokbusiness/probe.py",
    "tests/socialnative/googlemarketing/probe.py", "tests/socialnative/googlemarketing/cli_probe.py",
    "tests/socialnative/googleanalytics/googleanalytics_probe.py", "tests/socialnative/metamarketing/probe.py",
    str(SUPPORT / "frozen.py"), "tests/serviceworkflow/discovery.py",
    "tests/wrike/workflow.py", "tests/resend/workflow.py", "tests/documentocr/workflow.py",
    X_TLS, IG_TLS,
)


@unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "macOS Seatbelt required for the actual shell entry")
class LauncherControls(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="social launcher ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.trace = self.root / "trace.jsonl"
        self.case_dirs = self.root / "private builds"
        self.evidence = self.root / "private evidence"
        self.tools = self.root / "pinned tools"
        self.tools.mkdir()
        (self.tools / "python3").symlink_to(sys.executable)
        self.cli = self.put("pair/noko", "#!/bin/sh\nexit 0\n", executable=True)
        self.worker = self.put("pair/noko-storage", "#!/bin/sh\nexit 0\n", executable=True)
        shutil.copytree(HERE, self.root / SUPPORT, ignore=shutil.ignore_patterns("__pycache__"))
        files = ["tests/native_completion/social.sh", "tests/native_tests.py",
                 "scripts/check-modes.sh", "scripts/check_modes.py", "scripts/odin_paths.py", *MATRIX["sha256"]]
        for file in files:
            self.put(file, (ROOT / file).read_bytes())
        for entry in MATRIX["cases"].values():
            if "source" in entry:
                (self.root / entry["source"]).mkdir(parents=True, exist_ok=True)
        self.put("vendor/hako/lib/libhako_sqlite.a", "synthetic SQLite")
        self.put("vendor/odin-http-client/odin/tls/http.odin", "synthetic TLS")
        (self.root / "toolchain/core").mkdir(parents=True)
        self.put("pinned tools/odin", self.fake_odin(), executable=True)
        for peer in PEERS:
            self.peer(peer)

    def put(self, name, contents, executable=False):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(contents if isinstance(contents, bytes) else contents.encode())
        if executable:
            path.chmod(0o700)
        return path

    def recorder(self):
        return f"""
import json, os, sys
from pathlib import Path
import signal, subprocess
def record(kind, argv):
    with open({str(self.trace)!r}, 'a') as trace:
        trace.write(json.dumps([kind, argv, os.getcwd(), sorted(os.environ)]) + '\\n')
"""

    def fake_odin(self, failure=""):
        binary = ("#!/usr/bin/env python3\n" + self.recorder() + """
record('native', sys.argv)
names = sys.argv[1].removeprefix('-tests:').split(',')
if names[0].startswith('main.x_race_') or 'x.x_unused_approval_expiry_denies_before_consumption' in names:
    import socket
    with socket.socket() as listener:
        try:
            listener.bind(('127.0.0.1', 0))
        except PermissionError:
            pass
        else:
            raise AssertionError('Offline native case admitted loopback bind')
for i, name in enumerate(names):
    print(f'Test #{i} {name} changed state to Successful.')
tail = 'test in 1ms. The test was' if len(names) == 1 else 'tests in 1ms. All tests were'
print(f'Finished {len(names)} {tail} successful.')
""")
        return "#!/usr/bin/env python3\n" + self.recorder() + f"""
if sys.argv[1] == 'root':
    print({str(self.root / "toolchain")!r})
    sys.exit(0)
if sys.argv[1] == 'version':
    print('recording Odin')
    sys.exit(0)
record('compile', sys.argv[1:])
assert sys.argv[1] == 'build'
output = Path(next(flag.removeprefix('-out:') for flag in sys.argv if flag.startswith('-out:')))
output.write_text({binary!r})
output.chmod(0o700)
if output.name == 'googlemarketing-driver':
    {failure or 'pass'}
"""

    def peer(self, peer, suffix=None, *, settlement_stage="settlement-terminals"):
        if suffix is None:
            suffix = ""
            if peer == X_TLS:
                suffix = "sys.exit(subprocess.run(sys.argv[1:]).returncode)"
            if peer == X_EXECUTION_TLS:
                suffix = f"""
import socket
with socket.socket() as listener:
    listener.bind(('127.0.0.1', 0))
case, *command = sys.argv[1:]
if case == 'posts-decoder-coverage':
    for row in {x_decoder_tls.ROWS!r}:
        subprocess.run(command, check=True, env=dict(os.environ, NOKO_X_POSTS_COVERAGE_ROW=row))
else:
    sys.exit(subprocess.run(command).returncode)
"""
            if peer == X_PROBE:
                suffix = f"""
import hashlib
driver = Path(sys.argv[sys.argv.index('--driver') + 1])
assert Path(sys.argv[sys.argv.index('--work-root') + 1]).is_dir()
report = Path(sys.argv[sys.argv.index('--race-report') + 1])
with report.open('x') as stream:
    for row in {list(race_receipts("DIGEST", settlement_stage=settlement_stage))!r}:
        if 'binary_sha256' in row:
            row['binary_sha256'] = hashlib.sha256(driver.read_bytes()).hexdigest()
        stream.write(json.dumps(row) + '\\n')
"""
            if peer == X_READER:
                suffix = "assert Path('.raven').is_dir()"
            if peer == IG_TLS:
                suffix = f"print({report(IG_TESTS)!r}, end='')"
        body = self.recorder() + f"record({peer!r}, sys.argv)\n" + suffix + "\n"
        path = self.put(peer, body)
        # Synthetic scripts can record invocations in the private copy. The
        # repository's reviewed control pins are independently checked above.
        if peer in MATRIX["sha256"]:
            matrix = self.root / SUPPORT / "matrix.json"
            data = json.loads(matrix.read_text())
            data["sha256"][peer] = hashlib.sha256(path.read_bytes()).hexdigest()
            matrix.write_text(json.dumps(data))

    def launch(self, selected=None, release=None, worker=None):
        env = {
            "PATH": f"{self.tools}:/usr/bin:/bin",
            "ODIN_BUILD_ROOT": str(self.case_dirs),
            "RAVEN_OUTPUT_DIR": str(self.evidence),
            "PYTHONOPTIMIZE": "2",
            "PYTHONPATH": "/poisoned-import",
            "ODIN_TEST_NAMES": "other.synthetic_test",
            "HTTPS_PROXY": "http://synthetic-invalid",
            "NOKO_INSTAGRAM_TEST_PORT": "1",
            "NOKO_X_RACE_EVENT_FD": "999",
            "NOKO_X_EXECUTION_TLS_PORT": "1",
            "NOKO_X_POSTS_COVERAGE_ROW": "poisoned-row",
        }
        if selected is not None:
            env["NOKO_SOCIAL_CASES"] = selected
        if release is not None:
            env["ODIN_CHECK_RELEASE"] = release
        return subprocess.run(
            ["/bin/sh", "-eu", "tests/native_completion/social.sh", self.cli, worker or self.worker],
            cwd=self.root, env=env, capture_output=True, text=True, timeout=300,
        )

    def records(self):
        return [json.loads(line) for line in self.trace.read_text().splitlines()] if self.trace.exists() else []

    def check_exit(self, result, expected):
        evidence, = self.evidence.glob("native-social.*")
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        self.assertEqual((evidence / "exit-status").read_text(), f"{expected}\n")
        self.assertIn(str(evidence), result.stdout)
        self.assertEqual(list(self.case_dirs.glob("*/run.*")), [])
        self.assertEqual(self.cli.read_text(), "#!/bin/sh\nexit 0\n")
        self.assertEqual(self.worker.read_text(), "#!/bin/sh\nexit 0\n")
        return evidence

    def test_unselected_ordinary_launch_records_all_cases_and_exact_invocations(self):
        evidence = self.check_exit(self.launch(), 0)
        self.assertFalse((evidence / "bin").exists())
        observed = self.records()
        counts = Counter(kind for kind, *_ in observed)
        peer_counts = dict.fromkeys(PEERS, 1)
        peer_counts[X_EXECUTION_TLS] = 7
        self.assertEqual({peer: counts[peer] for peer in PEERS}, peer_counts)
        self.assertEqual(counts["native"], 37)
        self.assertEqual(set(counts), set(PEERS) | {"native", "compile"})
        compiled = [args for kind, args, *_ in observed if kind == "compile"]
        self.assertEqual(len(compiled), 30)
        outputs = Counter(Path(args[-1].removeprefix("-out:")).name for args in compiled)
        self.assertEqual(outputs["service-fixture"], 1)
        self.assertEqual(outputs["googlemarketing-driver"], 1)
        for args in compiled:
            self.assertEqual([flag for flag in args if flag.startswith("-o:")], ["-o:none"])
        for _, _, _, env in observed:
            self.assertTrue({"ODIN_TEST_NAMES", "HTTPS_PROXY", "NOKO_INSTAGRAM_TEST_PORT",
                             "NOKO_X_RACE_EVENT_FD", "NOKO_X_EXECUTION_TLS_PORT",
                             "PYTHONOPTIMIZE", "PYTHONPATH"}.isdisjoint(env))
        self.assertEqual(sum("NOKO_X_POSTS_COVERAGE_ROW" in env for _, _, _, env in observed), 12)
        self.check_new_invocations(observed, evidence, ["none"])
        self.check_x_invocations(observed, evidence)

    def check_x_invocations(self, observed, evidence):
        probe, = [(args, cwd) for kind, args, cwd, _ in observed if kind == X_PROBE]
        probe_args, probe_cwd = probe
        driver = str(evidence / "bin/x-driver")
        self.assertEqual(probe_args, [
            X_PROBE, "--driver", driver, "--work-root", probe_args[4],
            "--race-report", str(evidence / "x-race.jsonl"),
        ])
        self.assertTrue(probe_args[4].endswith("/cases/x-probe/tmp"))
        self.assertEqual(Path(probe_cwd), self.root)
        self.assertIn("X authenticated race report completed.", (evidence / "logs/x-probe.log").read_text())
        controls = [(args, env) for kind, args, _, env in observed if kind in X_DRIVER_CONTROLS]
        self.assertEqual([args[0] for args, _ in controls], list(X_DRIVER_CONTROLS))
        for args, env in controls:
            self.assertEqual(args[1:6], ["--driver", driver, "--openssl", "/usr/bin/openssl", "--work-root"])
            self.assertEqual(len(args), 7)
            self.assertTrue(args[6].endswith("/tmp"))
            self.assertTrue(all(key in env for key in ("HOME", "TMPDIR")))
        self.assertEqual([args for kind, args, _, _ in observed if kind in X_OFFLINE_CONTROLS],
                         [[peer, "-v"] for peer in X_OFFLINE_CONTROLS])
        execution = [(args, cwd) for kind, args, cwd, _ in observed if kind == X_EXECUTION_TLS]
        self.assertEqual([args[1] for args, _ in execution], [name for name, _ in X_SCENARIOS])
        self.assertTrue(all(cwd.endswith("/none") and "/cases/x-" in cwd for _, cwd in execution))
        binary = str(evidence / "bin/x-execution-expiry-none")
        for (args, _), (scenario, selector) in zip(execution, X_SCENARIOS, strict=True):
            if scenario == "posts-decoder-coverage":
                rows = evidence / "logs/x-posts-decoder-coverage-none-rows"
                self.assertEqual(set(rows.iterdir()), {rows / f"{row}.log" for row in x_decoder_tls.ROWS})
            else:
                self.assertEqual(args[2:], [
                    str(self.tools / "python3"), "-B", str(self.root / "tests/native_tests.py"),
                    binary, "1", selector,
                ])
        compiled = [args for kind, args, *_ in observed if kind == "compile"]
        connector, = [args for args in compiled if args[1] == "odin/connectors/x"]
        self.assertIn(X_EXECUTION_FLAG, connector)
        audits = [args for args in compiled if args[1] == f"{X_SUITE}/driver"]
        self.assertEqual(len(audits), 2)
        self.assertTrue(all(args[-3:-1] == list(X_FLAGS) for args in audits))
        self.assertTrue(all(set(args).isdisjoint(X_FLAGS) for args in compiled if args not in audits))
        self.assertTrue(all(X_EXECUTION_FLAG not in args for args in compiled if args != connector))
        selections = coverage.rows(evidence / "selections.tsv")
        for case, entry in MATRIX["cases"].items():
            if entry.get("source") == "odin/connectors/x" or case == "x-race-units":
                self.assertIn([f"{case}-none", str(len(entry["names"])), ",".join(entry["names"])], selections)

    def check_new_invocations(self, observed, evidence, modes):
        tls = [(args, cwd) for kind, args, cwd, _ in observed if kind == X_TLS]
        ig = [(args, cwd) for kind, args, cwd, _ in observed if kind == IG_TLS]
        strict, = [(args, cwd) for kind, args, cwd, _ in observed if kind == X_READER]
        strict_args, strict_cwd = strict
        self.assertEqual(strict_args, [str(self.root / X_READER), "--driver", str(evidence / "bin/x-reader-driver")])
        self.assertTrue(strict_cwd.endswith("/cases/x-reader-probe"))
        self.assertEqual(len(tls), len(modes))
        self.assertEqual(len(ig), len(modes))
        for mode, (tls_args, tls_cwd), (ig_args, ig_cwd) in zip(modes, tls, ig, strict=True):
            self.assertEqual(Path(tls_args[0]), Path(X_TLS))
            self.assertEqual(tls_args[1:], [str(self.tools / "python3"), "-B", "tests/native_tests.py",
                                           str(evidence / f"bin/x-processing-tls-{mode}"), "1", X_TEST])
            self.assertEqual(Path(tls_cwd), self.root)
            self.assertEqual(Path(ig_cwd), self.root)
            self.assertEqual(Path(ig_args[0]), Path(IG_TLS))
            self.assertTrue(ig_args[1].endswith(f"/cases/instagram-tls/{mode}"))
            self.assertEqual(ig_args[2:], [str(self.tools / "odin"), "-debug", f"-o:{mode}", "-vet-packages:main",
                                           "-custom-attribute:raven_checked,raven_wrap",
                                           "-define:ODIN_TEST_LOG_STATE_CHANGES=true"])
        selections = coverage.rows(evidence / "selections.tsv")
        for mode in modes:
            self.assertIn([f"x-reader-units-{mode}", "1", READER_TEST], selections)
            self.assertIn([f"instagram-tls-{mode}", "6", ",".join(IG_TESTS)], selections)
            self.assertTrue(any(row[0] == f"claims-units-{mode}" and row[1] == "11" for row in selections))

    def test_release_diagnostic_modes_add_speed_and_keep_single_strict_driver(self):
        selected = "claims-units x-processing-tls x-reader-units x-reader-probe instagram-tls"
        with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": "1"}):
            modes = check_modes.select(["none", "speed"])
            driver_mode = check_modes.tool()
        self.assertEqual(driver_mode, f"-o:{modes[-1]}")
        evidence = self.check_exit(self.launch(selected, "1"), 0)
        observed = self.records()
        compiled = [args for kind, args, *_ in observed if kind == "compile"]
        self.assertEqual(len(compiled), 7)
        for args in compiled:
            self.assertEqual(sum(flag.startswith("-o:") for flag in args), 1)
        expected_flags = Counter({f"-o:{mode}": 3 for mode in modes})
        expected_flags[driver_mode] += 1
        self.assertEqual(Counter(flag for args in compiled for flag in args if flag.startswith("-o:")),
                         expected_flags)
        self.assertEqual(sum("-define:NOKO_X_PROCESSING_TLS_TEST=true" in row for row in compiled), 2)
        self.check_new_invocations(observed, evidence, modes)

    def test_omitted_case_equal_count_substitution_duplicate_wrong_mode_and_changed_inventory(self):
        with patch.dict(os.environ, {"ODIN_CHECK_RELEASE": "1"}):
            wrong_mode = check_modes.tool().removeprefix("-o:")
        cases = [
            (SUPPORT / "x.sh", "-define:NOKO_X_RACE_AUDIT=true ", ""),
            (SUPPORT / "x.sh", "run_case x-attached x_driver_control attached_cases.py", ""),
            (SUPPORT / "x.sh", "run_case x-reader-probe x_reader_probe", ""),
            (SUPPORT / "x.sh", X_TEST, "soc_effects.unrelated"),
            (SUPPORT / "x.sh", "run_case x-reader-probe x_reader_probe",
             "run_case x-reader-probe x_reader_probe\nrun_case x-reader-probe x_reader_probe"),
            (SUPPORT / "x.sh", '"$unit_mode" -define:NOKO_X_PROCESSING_TLS_TEST=true',
             f'"{wrong_mode}" -define:NOKO_X_PROCESSING_TLS_TEST=true'),
            (SUPPORT / "inventory.json", '"ga_channel_group"', '"wrong_group"'),
        ]
        for file, needle, replacement in cases:
            with self.subTest(file=file, needle=needle):
                current = (self.root / file).read_text()
                self.assertIn(needle, current)
                self.put(file, current.replace(needle, replacement, 1))
                self.check_exit(self.launch(), 1)
                self.assertEqual(self.records(), [])
                self.put(file, current)
                shutil.rmtree(self.evidence)

    def test_bad_sibling_and_invalid_selectors_refuse_before_dispatch(self):
        other = self.put("other/noko-storage", "#!/bin/sh\nexit 0\n", executable=True)
        for result in (self.launch(worker=other), self.launch(""), self.launch("x-probe x-probe")):
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertEqual(self.records(), [])

    def test_x_decoder_rejects_a_peer_that_omits_one_successful_row(self):
        self.peer(X_EXECUTION_TLS, f"""
for row in {x_decoder_tls.ROWS[:-1]!r}:
    subprocess.run(sys.argv[2:], check=True, env=dict(os.environ, NOKO_X_POSTS_COVERAGE_ROW=row))
""")
        evidence = self.check_exit(self.launch("x-posts-decoder-coverage"), 1)
        log = evidence / "logs/x-posts-decoder-coverage-none.log"
        self.assertIn("incomplete decoder row receipts", log.read_text())
        self.assertTrue(log.read_text().endswith("\nExit status: 1\n"))

    def test_x_probe_rejects_stale_settlement_receipts_from_a_successful_peer(self):
        self.peer(X_PROBE, settlement_stage="settlement_terminals")
        evidence = self.check_exit(self.launch("x-probe"), 1)
        log = evidence / "logs/x-probe.log"
        self.assertTrue((evidence / "x-race.jsonl").is_file())
        self.assertIn("X race report rejected (ValueError)", log.read_text())
        self.assertTrue(log.read_text().endswith("\nExit status: 1\n"))
        self.assertEqual(coverage.rows(evidence / "cases.tsv"), [["case", "exit"], ["x-probe", "1"]])
        self.assertIn(["x-probe", "1", str(log)], coverage.rows(evidence / "commands.tsv"))

    def test_invalid_release_mode_refuses_before_dispatch(self):
        for value in ("0", "true", "yes", "11", " 1"):
            with self.subTest(value=value):
                result = self.launch("x-processing-tls instagram-tls", value)
                evidence = self.check_exit(result, 2)
                self.assertIn(f"ODIN_CHECK_RELEASE must be 1, or unset or empty, got '{value}'", result.stderr)
                self.assertEqual(coverage.rows(evidence / "dispatch.tsv"), [])
                self.assertEqual(self.records(), [])
                shutil.rmtree(self.evidence)

    def test_snapshot_refuses_retired_hako_archive_before_compile(self):
        archive = self.root / "vendor/hako/lib/libhako_sqlite.a"
        retired = self.root / "vendor/hako/.raven/libhako_sqlite.a"
        retired.parent.mkdir()
        archive.rename(retired)
        result = self.launch("googlemarketing-probe")
        self.check_exit(result, 1)
        self.assertIn("Social build plan:", result.stderr)
        self.assertIn("vendor/hako/lib/libhako_sqlite.a", result.stderr)
        self.assertEqual(self.records(), [])

    def test_snapshot_refuses_retired_tls_before_compile(self):
        tls = self.root / "vendor/odin-http-client/odin/tls"
        retired = self.root / "vendor/odin-http-client/.raven/tls"
        retired.parent.mkdir()
        tls.rename(retired)
        result = self.launch("googlemarketing-probe")
        self.check_exit(result, 1)
        self.assertIn("Social build plan:", result.stderr)
        self.assertIn("vendor/odin-http-client/odin/tls", result.stderr)
        self.assertEqual(self.records(), [])

    def test_release_rejects_shell_mode_matrix_drift_before_dispatch(self):
        # Change the copied shell helper while coverage uses the Python helper.
        helper = "scripts/check-modes.sh"
        original = (self.root / helper).read_text()
        for override in (
            'check_modes=${check_modes% *}',
            'check_modes="$check_modes $check_tool"',
            'check_modes="$check_tool ${check_modes% *}"',
        ):
            with self.subTest(override=override):
                self.put(helper, f"{original}\n{override}\n")
                result = self.launch("x-processing-tls instagram-tls", "1")
                self.check_exit(result, 1)
                self.assertIn("Social coverage: invalid social mode matrix", result.stderr)
                self.assertEqual(self.records(), [])
                shutil.rmtree(self.evidence)

    def test_failure_and_signal_are_not_overwritten_by_later_success(self):
        self.peer("tests/socialnative/googlemarketing/probe.py", "os.kill(os.getpid(), signal.SIGTERM)")
        selected = "googlemarketing-probe googlemarketing-cli"
        evidence = self.check_exit(self.launch(selected), 1)
        rows = coverage.rows(evidence / "cases.tsv")
        self.assertEqual(rows, [["case", "exit"], ["googlemarketing-probe", "143"], ["googlemarketing-cli", "0"]])
        self.assertEqual(sum(kind == "compile" for kind, *_ in self.records()), 1)

    def test_reused_failed_build_never_reaches_either_consumer(self):
        self.put("pinned tools/odin", self.fake_odin("sys.exit(19)"), executable=True)
        selected = "googlemarketing-probe googlemarketing-cli"
        evidence = self.check_exit(self.launch(selected), 1)
        self.assertEqual([kind for kind, *_ in self.records()], ["compile"])
        log = evidence / "logs/googlemarketing-driver-build.log"
        self.assertTrue(log.read_text().endswith("\nExit status: 19\n"))

    def test_reader_pin_refuses_frozen_discovery_before_dispatch(self):
        probe = (ROOT / X_READER).read_bytes()
        self.put(X_READER, probe)
        matrix = self.root / SUPPORT / "matrix.json"
        data = json.loads(matrix.read_text())
        data["sha256"][X_READER] = MATRIX["sha256"][X_READER]
        matrix.write_text(json.dumps(data))
        self.check_exit(self.launch("frozen-discovery"), 0)
        observed = self.records()
        self.assertEqual([kind for kind, *_ in observed], [str(SUPPORT / "frozen.py")])
        shutil.rmtree(self.evidence)

        self.put(X_READER, probe[:-1] + b" ")
        result = self.launch("frozen-discovery")
        evidence = self.check_exit(result, 1)
        self.assertIn(f"Social coverage: social control input differs: {X_READER}", result.stderr)
        self.assertEqual(coverage.rows(evidence / "cases.tsv"), [["case", "exit"]])
        self.assertEqual(coverage.rows(evidence / "commands.tsv"), [["command", "exit", "log"]])
        self.assertEqual(self.records(), observed)

    def test_peer_drift_and_forged_empty_instagram_success_refuse(self):
        self.peer(IG_TLS, "pass")
        evidence = self.check_exit(self.launch("instagram-tls"), 1)
        self.assertTrue((evidence / "logs/instagram-tls-none.log").read_text().endswith("\nExit status: 1\n"))
        shutil.rmtree(self.evidence)
        self.peer(X_READER, f"Path({str(self.root / X_READER)!r}).write_text('changed')")
        evidence = self.check_exit(self.launch("x-reader-probe"), 1)
        self.assertTrue(json.loads((evidence / "build-plan.json").read_text())["invalid"])


if __name__ == "__main__":
    unittest.main()
