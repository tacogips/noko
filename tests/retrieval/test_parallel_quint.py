"""Regression tests for scripts/local_quint.py, the collision-free Quint verifier.

Run directly: `mise exec -- python -B tests/retrieval/test_parallel_quint.py`
(or by unittest discovery rooted at tests/retrieval). Private scratch comes
from RAVEN_RUN_DIR; when unset the test re-executes itself under Raven's
builds-run lifecycle or creates one private run directory under the active
Raven home. `--cheap` runs only the deterministic cases (used by check.py);
the real concurrent safe + reachability pair runs only in the default mode."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import local_quint as lq  # noqa: E402
from migration import run_workflow as rw  # noqa: E402
from test_native_quint_cases import FormalCaseHistory, NativeCases  # noqa: E402

MODEL = ROOT / "odin/retrieval/model.qnt"
FAKE = r'''
import json, os, signal, sys, time
scenario = json.loads(sys.argv[1]); port = sys.argv[2]
if scenario.get("apalache", True):
    os.makedirs("_apalache-out/run", exist_ok=True)
    open("_apalache-out/run/log", "w").write("x")
for line in scenario["lines"]:
    print(line.replace("{port}", port), flush=True)
if scenario.get("sleep"):
    time.sleep(scenario["sleep"])
if scenario.get("signal"):
    os.kill(os.getpid(), signal.SIGKILL)
sys.exit(scenario["code"])
'''


SIGNAL_CHECKER = r"""
import os, signal, subprocess, sys, time
from pathlib import Path

ready, stubborn = Path(sys.argv[1]), sys.argv[2] == "stubborn"
if stubborn:
    child_ready = ready.with_suffix(".child")
    code = (
        "import os, signal, sys, time; from pathlib import Path; "
        "signal.signal(signal.SIGTERM, signal.SIG_IGN); "
        "Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(30)"
    )
    child = subprocess.Popen([sys.executable, "-B", "-c", code, str(child_ready)])
    end = time.monotonic() + 5
    while not child_ready.is_file() and time.monotonic() < end:
        time.sleep(0.01)
    assert child_ready.is_file()
    assert child.poll() is None
ready.write_text(str(os.getpid()))
time.sleep(30)
"""

SIGNAL_SUPERVISOR = r"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import sys

sys.path.insert(0, sys.argv[1])
import local_quint

work, checker, arrangement = Path(sys.argv[2]), sys.argv[3], sys.argv[4]

def verify_one(name):
    argv = [sys.executable, "-B", "-c", checker, str(work / (name + ".ready")), arrangement]
    first = local_quint._run(argv, work, work / (name + ".log"), 30)
    late = [sys.executable, "-B", "-c", "from pathlib import Path; Path('late-launch').touch()"]
    second = local_quint._run(late, work, work / (name + ".late.log"), 30)
    print(name, first, second, flush=True)
    assert first[2] is not None and "stopped by a signal" in first[2], first
    assert "stopped by a signal before launch" in second[2], second
    (work / (name + ".classified")).touch()

with local_quint.stop_on_signal():
    if arrangement == "pool":
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = [pool.submit(verify_one, name) for name in ("first", "second")]
            for future in futures:
                future.result()
    else:
        verify_one("first")
"""


def launch(port, pid=4242):
    return [f"[debug] Launching Apalache server on 127.0.0.1:{port}", f"[debug] Apalache child pid {pid}"]


def safe_lines(port="{port}"):
    return [*launch(port), "[ok] No violation found (1234ms).", "You can use --verbosity=3 to see more."]


def reach_lines(name, port="{port}"):
    return [*launch(port), "[violation] Found an issue (987ms).", f"  ❌ {name}",  # real Quint indents the name
            "[State 0] { phase: 0 }", "error: found a counterexample"]


def run_root():
    return os.environ["RAVEN_RUN_DIR"]


class Fixture(unittest.TestCase):
    def setUp(self):
        self.work = Path(tempfile.mkdtemp(prefix="lq-work.", dir=run_root()))
        (ROOT / ".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="lq-evidence.", dir=ROOT / ".raven"))

    def verify(self, scenarios, expect="reachable", invariant="neverReturn", timeout=60, allocate=None, step="step"):
        calls = []
        fake = self.work / "fake.py"
        fake.write_text(FAKE)

        def builder(model, inv, depth, port):
            calls.append(port)
            scenario = scenarios[min(len(calls), len(scenarios)) - 1]
            return [sys.executable, "-B", str(fake), json.dumps(scenario), str(port)]
        kwargs = {"allocate": allocate} if allocate else {}
        try:
            return lq._verify_legacy_fixture(MODEL, invariant, 8, expect, self.work, self.evidence, step, timeout=timeout,
                             argv_builder=builder, **kwargs), calls
        except lq.LocalQuintError as error:
            return error, calls


class ArgvAndAllocation(Fixture):
    def test_argv_is_explicit_direct_and_verbose(self):
        argv = lq.build_argv(MODEL, "safe", 8, 4321)
        self.assertEqual(argv, ["quint", "verify", str(MODEL), "--invariant", "safe", "--max-steps", "8",
                                "--server-endpoint", "127.0.0.1:4321", "--verbosity", "4"])
        with self.assertRaises(ValueError):
            lq.build_argv("relative.qnt", "safe", 8, 4321)

    def test_ports_are_os_assigned_distinct_and_never_default(self):
        ports = [lq.allocate_endpoint() for _ in range(25)]
        self.assertEqual(len(set(ports)), 25)
        self.assertNotIn(lq.DEFAULT_APALACHE_PORT, ports)
        self.assertTrue(all(0 < p < 65536 for p in ports))

    def test_avoided_and_default_ports_are_skipped(self):
        real = socket.socket
        order = [8822, 5001, 5002]

        class Scripted:
            def __init__(self, *a):
                self.port = order.pop(0)

            def bind(self, address):
                self.address = address

            def getsockname(self):
                return ("127.0.0.1", self.port)

            def close(self):
                pass
        port = lq.allocate_endpoint(avoid={5001}, sockets=Scripted)
        self.assertEqual(port, 5002)
        self.assertIs(socket.socket, real)

    def test_work_root_must_be_private_scratch(self):
        outside = Path(tempfile.mkdtemp(prefix="lq-outside.", dir=ROOT / ".raven"))
        with self.assertRaises(ValueError):
            lq.verify(MODEL, "safe", 8, "safe", outside, self.evidence, "step")
        with self.assertRaises(ValueError):
            lq.verify("odin/retrieval/model.qnt", "safe", 8, "safe", self.work, self.evidence, "step")


class Classification(unittest.TestCase):
    port = 4321

    def judge(self, lines, code, expect="reachable", invariant="neverReturn", ran=True, **kw):
        text = "\n".join(l.replace("{port}", str(self.port)) for l in lines) + "\n"
        return lq.classify(text, code, invariant, expect, self.port, ran, **kw)

    def test_genuine_safe_and_reachable(self):
        self.assertTrue(self.judge(safe_lines(), 0, "safe", "safe")["accepted"])
        self.assertTrue(self.judge(reach_lines("neverReturn"), 1)["accepted"])
        colored = [f"\x1b[32m{l}\x1b[0m" for l in reach_lines("neverReturn")]
        self.assertTrue(self.judge(colored, 1)["accepted"])

    def test_benign_protobuf_advisory_is_not_infrastructure_failure(self):
        warn = "WARNING: Vulnerable protobuf generated type in use: io.grpc.reflection.v1alpha.ServerReflectionRequest"
        good = reach_lines("neverReturn")
        self.assertTrue(self.judge([warn, *good], 1)["accepted"])
        self.assertTrue(self.judge([*good[:2], warn, *good[2:]], 1)["accepted"])
        self.assertTrue(self.judge([warn, *safe_lines()], 0, "safe", "safe")["accepted"])
        # Other grpc/exception lines still fail closed.
        self.assertFalse(self.judge([*good, "io.grpc.StatusRuntimeException: UNAVAILABLE"], 1)["accepted"])
        self.assertFalse(self.judge([*good, warn + " exception"], 1)["accepted"])

    def test_rejects_every_malformed_reachability_form(self):
        good = reach_lines("neverReturn")
        cases = {
            "wrong exit": (good, 2), "zero exit": (good, 0), "signal": (good, -9), "none": (good, None),
            "generic violated": ([*launch("{port}"), "invariant violated"], 1),
            "other invariant": (reach_lines("neverPublish"), 1),
            "prefix match": (reach_lines("neverReturnLater"), 1),
            "no name": ([l for l in good if not l.lstrip().startswith("❌")], 1),
            "second name": ([*good, "❌ neverPublish"], 1),
            "echo only": ([*launch("{port}"), "quint verify --invariant neverReturn"], 1),
            "conflicting": ([*good, "[ok] No violation found (5ms)."], 1),
            "repeated": ([*good, "[violation] Found an issue (5ms)."], 1),
            "partial": (good[:3], 1),
            "no counterexample line": ([l for l in good if l != lq.COUNTEREXAMPLE], 1),
            "empty trace": ([l for l in good if not l.startswith("[State")], 1),
            "deadlock": ([*good, "Deadlock detected"], 1),
            "bad elapsed": ([l.replace("987ms", "9.8s") for l in good], 1),
            "empty": ([], 1),
        }
        for label, (lines, code) in cases.items():
            self.assertFalse(self.judge(lines, code)["accepted"], label)

    def test_rejects_every_malformed_safe_form(self):
        good = safe_lines()
        cases = {
            "nonzero": (good, 1), "signal": (good, -15),
            "violation": ([*good, "[violation] Found an issue (5ms)."], 0),
            "error": ([*good, "error: found a counterexample"], 0),
            "missing ok": (launch("{port}"), 0),
            "bad ok": ([*launch("{port}"), "[ok] No violation found."], 0),
            "repeated ok": ([*good, "[ok] No violation found (1ms)."], 0),
        }
        for label, (lines, code) in cases.items():
            self.assertFalse(self.judge(lines, code, "safe", "safe")["accepted"], label)

    def test_infrastructure_evidence_rejects_even_with_convincing_results(self):
        good = reach_lines("neverReturn")
        for extra in ("java.net.ConnectException: Connection refused", "Address already in use",
                      "Failed to connect to the server", "Reusing an existing Apalache server"):
            self.assertFalse(self.judge([*good, extra], 1)["accepted"], extra)
        self.assertFalse(self.judge([l for l in good if "Launching" not in l], 1)["accepted"])
        self.assertFalse(self.judge([l for l in good if "pid" not in l], 1)["accepted"])
        self.assertFalse(self.judge(good, 1, ran=False)["accepted"])
        wrong_port = [l.replace("{port}", "9") for l in reach_lines("neverReturn", "{port}")]
        self.assertFalse(lq.classify("\n".join(wrong_port), 1, "neverReturn", "reachable", 4321, True)["accepted"])

    def test_timeout_and_launch_failure(self):
        self.assertEqual(self.judge(reach_lines("neverReturn"), None, timed_out=True)["reason"], "timeout")
        self.assertIn("launch failure", self.judge([], None, launch_error="OSError")["reason"])

    def test_diagnostic_is_cut_at_the_named_limit(self):
        self.assertEqual(lq.DIAGNOSTIC_LIMIT, 160)
        prefix = "Connection refused "
        exact = prefix + "x" * (lq.DIAGNOSTIC_LIMIT - len(prefix))
        over = exact + "TAIL"
        good = reach_lines("neverReturn")
        verdicts = {}
        for label, line in (("exact", exact), ("over", over)):
            verdicts[label] = self.judge([*good, line], 1)
            self.assertFalse(verdicts[label]["accepted"], label)
        self.assertEqual(verdicts["exact"]["reason"], "infrastructure failure: " + exact)
        self.assertEqual(verdicts["over"]["reason"], "infrastructure failure: " + exact)
        self.assertNotIn("TAIL", verdicts["over"]["reason"])

    def test_partial_port_on_either_side_is_not_launch_evidence(self):
        for label, other in (("digit before", f"1{self.port}"), ("digit after", f"{self.port}7")):
            lines = [f"[debug] Launching Apalache server on 127.0.0.1:{other}", "[debug] Apalache child pid 4242",
                     *reach_lines("neverReturn")[2:]]
            result = self.judge(lines, 1)
            self.assertFalse(result["accepted"], label)
            self.assertEqual(result["reason"], "no launch evidence for the chosen endpoint", label)

    def test_partial_port_does_not_excuse_a_reused_server(self):
        for other in (f"1{self.port}", f"{self.port}7"):
            reuse = f"[debug] Reusing existing Apalache server on 127.0.0.1:{other}"
            partial = [f"[debug] Launching Apalache server on 127.0.0.1:{other}", "[debug] Apalache child pid 4242"]
            for lines in ([reuse, *reach_lines("neverReturn")], [reuse, *partial, *reach_lines("neverReturn")[2:]]):
                result = self.judge(lines, 1)
                self.assertFalse(result["accepted"], other)
                self.assertFalse(result["bind_conflict"], other)
                self.assertIn("existing server was reused", result["reason"])

    def test_only_unambiguous_bind_conflict_is_retryable(self):
        bind = self.judge(["Address already in use"], 1)
        self.assertTrue(bind["bind_conflict"] and not bind["accepted"])
        mixed = self.judge([*reach_lines("neverReturn"), "Address already in use"], 1)
        self.assertFalse(mixed["bind_conflict"])
        self.assertFalse(self.judge(["Connection refused"], 1)["bind_conflict"])


class SupervisedAttempts(Fixture):
    def test_success_records_distinct_cwd_log_and_endpoint(self):
        records, calls = self.verify([{"lines": reach_lines("neverReturn"), "code": 1}])
        self.assertEqual(len(records), 1)
        record = records[0]
        self.assertTrue(record["accepted"])
        self.assertEqual(record["exit"], 1)
        self.assertEqual(record["endpoint"], f"127.0.0.1:{calls[0]}")
        self.assertTrue((self.evidence / "step-attempt1.log").is_file())
        self.assertTrue((self.work / Path(record["cwd"]).name).is_dir())
        saved = json.loads((self.evidence / "step.attempts.json").read_text())
        self.assertEqual(saved[0]["verdict"], record["verdict"])

    def test_bind_conflict_retries_once_on_new_port_and_cwd_keeping_both_logs(self):
        records, calls = self.verify([{"lines": ["Address already in use"], "code": 1, "apalache": False},
                                      {"lines": reach_lines("neverReturn"), "code": 1}])
        self.assertEqual([r["accepted"] for r in records], [False, True])
        self.assertNotEqual(records[0]["endpoint"], records[1]["endpoint"])
        self.assertNotEqual(records[0]["cwd"], records[1]["cwd"])
        self.assertIn("Address already in use", (self.evidence / "step-attempt1.log").read_text())
        self.assertIn("[violation]", (self.evidence / "step-attempt2.log").read_text())

    def test_repeated_collision_fails_with_both_logs_and_summary(self):
        bind = {"lines": ["Address already in use"], "code": 1, "apalache": False}
        error, calls = self.verify([bind, bind, bind])
        self.assertIsInstance(error, lq.LocalQuintError)
        self.assertEqual(len(calls), 2)
        self.assertEqual(len(error.records), 2)
        self.assertTrue(all(not r["accepted"] for r in error.records))
        self.assertTrue((self.evidence / "step-attempt1.log").is_file())
        self.assertTrue((self.evidence / "step-attempt2.log").is_file())
        self.assertEqual(len(json.loads((self.evidence / "step.attempts.json").read_text())), 2)

    def test_collision_after_allocation_never_reuses_a_port(self):
        seen = []
        real = lq.allocate_endpoint

        def recording(avoid=()):
            port = real(avoid=avoid)
            seen.append((port, set(avoid)))
            return port
        bind = {"lines": ["Address already in use"], "code": 1, "apalache": False}
        self.verify([bind, bind], allocate=recording)
        self.assertEqual(seen[1][1], {seen[0][0]})
        self.assertNotEqual(seen[0][0], seen[1][0])

    def test_existing_server_and_failed_launch_with_plausible_output_fail_without_retry(self):
        reuse = reach_lines("neverReturn")
        reuse.insert(0, "[debug] Reusing existing Apalache server")
        scenarios = ({"lines": reuse, "code": 1},
                     {"lines": reach_lines("neverReturn"), "code": 1, "apalache": False},
                     {"lines": ["Connection refused", *reach_lines("neverReturn")], "code": 1})
        for i, scenario in enumerate(scenarios):
            error, calls = self.verify([scenario], step=f"case{i}")
            self.assertIsInstance(error, lq.LocalQuintError)
            self.assertEqual(len(calls), 1)
            self.assertTrue((self.evidence / f"case{i}-attempt1.log").read_text())

    def test_signal_timeout_and_missing_executable(self):
        error, _ = self.verify([{"lines": reach_lines("neverReturn"), "code": 1, "signal": True}], step="sig")
        self.assertIn("signal", str(error.records[0]["verdict"]))
        error, _ = self.verify([{"lines": reach_lines("neverReturn"), "code": 1, "sleep": 30}], timeout=1,
                               step="timeout")
        self.assertTrue(error.records[0]["timeout"])
        self.assertEqual(error.records[0]["verdict"], "timeout")
        with self.assertRaises(lq.LocalQuintError) as caught:
            lq._verify_legacy_fixture(MODEL, "safe", 8, "safe", self.work, self.evidence, "step",
                      argv_builder=lambda *a: [str(self.work / "missing-binary")])
        self.assertIn("launch failure", caught.exception.records[0]["verdict"])

    def test_exception_reaps_the_group_and_preserves_the_exception(self):
        real_popen = subprocess.Popen
        started = []

        def checker(*args, **kwargs):
            child = real_popen(*args, **kwargs)
            if started:
                return child
            started.append(child)
            wait = child.wait

            def fail_once(*args, **kwargs):
                child.wait = wait
                raise RuntimeError("wait failed")

            child.wait = fail_once
            return child

        with mock.patch.object(lq.subprocess, "Popen", side_effect=checker):
            with self.assertRaisesRegex(RuntimeError, "^wait failed$"):
                lq._run([sys.executable, "-B", "-c", "import time; time.sleep(30)"],
                        self.work, self.evidence / "exception.log", 30)
        self.assertEqual(len(started), 1)
        self.assertIsNotNone(started[0].returncode)
        groups = subprocess.check_output(["/bin/ps", "-axo", "pgid="], text=True, timeout=5).split()
        self.assertNotIn(str(started[0].pid), groups)

    def test_termination_reaps_owned_checkers_and_prevents_new_launches(self):
        for arrangement in ("single", "pool", "stubborn"):
            with self.subTest(arrangement=arrangement):
                work = self.work / arrangement
                work.mkdir()
                names = ("first", "second") if arrangement == "pool" else ("first",)
                ready = [work / (name + ".ready") for name in names]
                argv = [sys.executable, "-B", "-c", SIGNAL_SUPERVISOR, str(ROOT / "scripts"),
                        str(work), SIGNAL_CHECKER, arrangement]
                groups = []
                with (self.evidence / (arrangement + ".log")).open("wb") as output:
                    proc = subprocess.Popen(argv, stdout=output, stderr=subprocess.STDOUT)
                    try:
                        end = time.monotonic() + 10
                        while not all(p.is_file() and p.stat().st_size for p in ready):
                            self.assertIsNone(proc.poll())
                            self.assertLess(time.monotonic(), end, "checkers never became ready")
                            time.sleep(0.01)
                        groups = [int(p.read_text()) for p in ready]
                        proc.send_signal(signal.SIGTERM)
                        self.assertEqual(proc.wait(timeout=16), 143)
                        self.assertFalse((work / "late-launch").exists())
                        for name in names:
                            self.assertTrue((work / (name + ".classified")).is_file(),
                                            (self.evidence / (arrangement + ".log")).read_text())
                        remaining = subprocess.check_output(["/bin/ps", "-axo", "pgid="], text=True, timeout=5).split()
                        for group in groups:
                            self.assertNotIn(str(group), remaining)
                    finally:
                        if proc.poll() is None:
                            proc.terminate()
                            try:
                                proc.wait(timeout=16)
                            except subprocess.TimeoutExpired:
                                proc.kill()
                                proc.wait(timeout=5)
                        for group in groups:
                            try:
                                os.killpg(group, signal.SIGKILL)
                            except ProcessLookupError:
                                pass
                            except PermissionError:
                                if lq._group_exists(group):
                                    raise

    def test_sink_receives_failed_attempts(self):
        sink = []
        bind = {"lines": ["Address already in use"], "code": 1, "apalache": False}
        fake = self.work / "fake.py"
        fake.write_text(FAKE)
        with self.assertRaises(lq.LocalQuintError):
            lq._verify_legacy_fixture(MODEL, "neverReturn", 8, "reachable", self.work, self.evidence, "step", sink=sink,
                      argv_builder=lambda m, i, d, p: [sys.executable, "-B", str(fake), json.dumps(bind), str(p)])
        self.assertEqual(len(sink), 2)


def prepare_run_dir(root, environ, raven_exists, print_home, token=None):
    """Plan scratch for direct execution. Returns (mode, run_dir_or_None)."""
    if environ.get("RAVEN_RUN_DIR"):
        return "environment", Path(environ["RAVEN_RUN_DIR"])
    if raven_exists:
        return "raven", None
    home = Path(print_home() or root / ".raven")
    home.mkdir(parents=True, exist_ok=True)
    run = home / ("run." + (token or secrets.token_hex(8)))
    run.mkdir(mode=0o700)
    os.chmod(run, 0o700)
    return "created", run


def source_raven(root):
    try:
        return rw.raven_executable(root)
    except FileNotFoundError:
        if (root / ".raven").is_symlink():
            raise
        return None


def raven_home(root):
    executable = source_raven(root)
    return rw.raven_path(executable, root, "home") if executable else None


def reexec_raven(root):
    slot = root / ".raven"
    managed = slot.is_symlink()
    if os.path.lexists(slot) and not slot.is_dir():
        raise ValueError(f"{slot} is not a usable directory")
    executable = source_raven(root)
    setup = rw.raven_setup(root)
    if setup is not None and os.path.lexists(slot):
        setup["placement"](executable, root.resolve(), local=True)
    elif managed:
        configured = rw.raven_path(executable, root, "builds", "path")
        if configured.is_symlink() or not configured.is_dir() or not slot.samefile(configured):
            raise ValueError(f"{slot} does not point to this checkout's build path at {configured}")
    verifier = slot / "raven"
    if not verifier.exists():
        return None
    if executable:
        return executable
    if not stat.S_ISREG(verifier.lstat().st_mode) or not os.access(verifier, os.X_OK):
        raise ValueError(f"{verifier} is not a physical executable")
    return verifier


class RunDirectoryResolution(unittest.TestCase):
    def setUp(self):
        self.base = Path(self.enterContext(tempfile.TemporaryDirectory(
            prefix="lq-resolve.", dir=run_root()))).resolve()

    def cli(self, body, relative="bin/raven"):
        exe = self.base / relative
        exe.parent.mkdir(parents=True, exist_ok=True)
        exe.write_text("#!/bin/sh\n" + body + "\n")
        exe.chmod(0o700)
        return exe

    def dispatch(self, *argv, inherited=""):
        with mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": inherited}), mock.patch(__name__ + ".ROOT", self.base):
            return main(list(argv))

    def test_inherited_run_never_inspects_executables(self):
        with mock.patch(__name__ + ".reexec_raven", side_effect=AssertionError("inspected executable")), \
                mock.patch(__name__ + ".suites", return_value=unittest.TestSuite()):
            self.assertEqual(self.dispatch("--cheap", inherited=str(self.base)), 0)
        self.assertFalse((self.base / ".raven").exists())

    def test_failed_or_invalid_lookup_never_allocates_fallback(self):
        for body in ("echo denied >&2; exit 17", "echo relative", "echo", "printf '/valid\\n/extra\\n'"):
            with self.subTest(body=body):
                self.cli(body)
                self.assertEqual(self.dispatch("--cheap"), 1)
                self.assertFalse((self.base / ".raven").exists())
        exe = self.base / "bin/raven"
        exe.chmod(0o600)
        self.assertEqual(self.dispatch("--cheap"), 1)
        self.assertFalse((self.base / ".raven").exists())

    def test_managed_link_never_executes_linked_verifier(self):
        elsewhere = self.base / "other output"
        elsewhere.mkdir()
        (self.base / ".raven").symlink_to(elsewhere)
        self.cli("touch decoy-ran; exit 99", ".raven/raven")
        self.assertEqual(self.dispatch("--cheap"), 1)
        self.cli("""printf '%s\\n' "$PWD/mismatched output" """)
        self.assertEqual(self.dispatch("--cheap"), 1)
        self.assertFalse((self.base / "decoy-ran").exists())
        self.assertEqual(sorted(path.name for path in elsewhere.iterdir()), ["raven"])

    def test_managed_reexec_uses_trusted_cli_after_configured_path_query(self):
        output = self.base / "configured output"
        output.mkdir()
        (self.base / ".raven").symlink_to(output)
        self.cli("touch decoy-ran; exit 99", ".raven/raven")
        exe = self.cli("""test "$*" = 'builds path' || exit 12
printf '%s\\n' "$PWD/configured output"
""")
        real_run = subprocess.run
        commands = []

        def call(command, **kwargs):
            self.assertEqual(kwargs["cwd"], self.base)
            commands.append(command)
            if command == [str(exe), "builds", "path"]:
                return real_run(command, **kwargs)
            return subprocess.CompletedProcess(command, 27)

        with mock.patch.object(subprocess, "run", side_effect=call):
            self.assertEqual(self.dispatch("--cheap", "forward me"), 27)
        self.assertEqual(commands, [
            [str(exe), "builds", "path"],
            [str(exe), "builds", "run", "--", sys.executable, "-B",
             str(Path(__file__).resolve()), "--cheap", "forward me"],
        ])
        self.assertFalse((self.base / "decoy-ran").exists())

    def test_reexec_uses_exact_argv_and_returns_child_status(self):
        verifier = self.cli("exit 99", ".raven/raven")
        for executable in (verifier, self.base / "bin/raven"):
            with self.subTest(executable=executable):
                if executable != verifier:
                    self.cli("exit 99")
                with mock.patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 27)) as run:
                    self.assertEqual(self.dispatch("--cheap", "forward me"), 27)
                run.assert_called_once_with([str(executable), "builds", "run", "--", sys.executable, "-B",
                                             str(Path(__file__).resolve()), "--cheap", "forward me"], cwd=self.base)

    def test_active_lookup_allocates_and_cleans_distinct_private_runs(self):
        home = self.base / "active home "
        self.cli("""test "$1" = home || exit 12; printf '%s\\n' "$PWD/active home " """)
        visited = []

        def suite(cheap):
            self.assertTrue(cheap)
            run = Path(os.environ["RAVEN_RUN_DIR"])
            self.assertEqual(run.parent, home)
            self.assertRegex(run.name, r"^run\.[0-9a-f]{16}$")
            self.assertEqual(run.stat().st_mode & 0o777, 0o700)
            visited.append(run)
            return unittest.TestSuite()

        with mock.patch(__name__ + ".suites", side_effect=suite):
            self.assertEqual(self.dispatch("--cheap"), 0)
            self.assertEqual(self.dispatch("--cheap"), 0)
        self.assertEqual(len(set(visited)), 2)
        self.assertEqual(list(home.iterdir()), [])
        self.assertFalse((self.base / ".raven").exists())

    def test_environment_wins(self):
        self.assertEqual(prepare_run_dir(self.base, {"RAVEN_RUN_DIR": "x"}, True, lambda: None), ("environment", Path("x")))

    def test_built_checkout_reexecutes_under_raven(self):
        self.assertEqual(prepare_run_dir(self.base, {}, True, lambda: None), ("raven", None))

    def test_clean_checkout_creates_private_run_under_active_home(self):
        home = self.base / "home"
        mode, run = prepare_run_dir(self.base, {}, False, lambda: str(home), token="0123456789abcdef")
        self.assertEqual((mode, run), ("created", home / "run.0123456789abcdef"))
        self.assertEqual(run.stat().st_mode & 0o777, 0o700)

    def test_fallback_home_is_dot_raven_in_checkout_never_tmp(self):
        mode, run = prepare_run_dir(self.base, {}, False, lambda: None)
        self.assertEqual(run.parent, self.base / ".raven")
        self.assertRegex(run.name, r"^run\.[0-9a-f]{16}$")

    def test_two_creations_are_distinct(self):
        a = prepare_run_dir(self.base, {}, False, lambda: None)[1]
        b = prepare_run_dir(self.base, {}, False, lambda: None)[1]
        self.assertNotEqual(a, b)


class ManyConcurrentCallers(Fixture):
    def test_eight_overlapping_callers_get_distinct_endpoints_logs_and_directories(self):
        callers = 8
        depth = 8
        scenario = {"lines": reach_lines("neverReturn"), "code": 1, "sleep": 1}
        fake = self.work / "fake.py"
        fake.write_text(FAKE)
        outcomes = {}
        barrier = threading.Barrier(callers)

        def work(index):
            barrier.wait()
            try:
                outcomes[index] = lq._verify_legacy_fixture(
                    MODEL, "neverReturn", depth, "reachable", self.work, self.evidence, f"many{index}",
                    argv_builder=lambda m, i, d, p: [sys.executable, "-B", str(fake), json.dumps(scenario), str(p)])
            except Exception as error:  # reported below
                outcomes[index] = error
        threads = [threading.Thread(target=work, args=(i,)) for i in range(callers)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        records = [r for o in outcomes.values() for r in (o if isinstance(o, list) else [])]
        self.assertEqual(len(records), callers, outcomes)
        self.assertEqual(len({r["endpoint"] for r in records}), callers)
        self.assertEqual(len({r["cwd"] for r in records}), callers)
        self.assertNotIn(str(lq.DEFAULT_APALACHE_PORT), {r["endpoint"].split(":")[1] for r in records})
        self.assertLess(max(r["started"] for r in records), min(r["ended"] for r in records))


class CheckWiring(unittest.TestCase):
    """verify:retrieval must reach Quint only through the helper, for all six checks."""

    def test_check_py_has_no_direct_quint_verify_and_keeps_all_goals(self):
        import ast
        source = (ROOT / "tests/retrieval/check.py").read_text()
        literals = [n.value for n in ast.walk(ast.parse(source))
                    if isinstance(n, ast.Constant) and isinstance(n.value, str)]
        self.assertNotIn("verify", literals, "check.py must not invoke `quint verify` directly")
        self.assertNotIn("--server-endpoint", literals)
        for goal in ("safe", "neverPublish", "neverReturn", "neverRevoked", "neverInterrupted", "neverStale"):
            self.assertIn(goal, literals)
        self.assertRegex(source, r"verify_quint\([^\n]*,\s*8,")
        self.assertIn("--cheap", literals)
        self.assertRegex(source, r"SEEDS = 20\b")


def snapshot(*paths):
    state = {}
    for path in paths:
        files = sorted(str(p) for p in Path(path).rglob("*")) if Path(path).exists() else []
        state[str(path)] = files
    return state


class RealParallelVerification(Fixture):
    """Overlapping real safe and neverReturn checks against the retrieval model."""

    def test_concurrent_safe_and_reachability_checks_are_independent_and_genuine(self):
        watched = (ROOT / "_apalache-out", ROOT / ".raven/_apalache-out")
        before = snapshot(*watched)
        from local_quint_native import pair_reservations
        from migration import run_checks

        barrier = threading.Barrier(2)
        purpose = "overlap-" + secrets.token_hex(16)

        def work(key, invariant, expect, reservation):
            try:
                return lq.verify(MODEL, invariant, 8, expect, self.work, self.evidence, key,
                                 reservation=reservation, search_barrier=barrier, purpose=purpose)
            except BaseException:
                barrier.abort()
                raise

        with lq.stop_on_signal(), pair_reservations(run_checks) as (first, second):
            with ThreadPoolExecutor(max_workers=2) as pool:
                safe_job = pool.submit(work, "safe", "safe", "safe", first)
                try:
                    reach_job = pool.submit(work, "reach", "neverReturn", "reachable", second)
                except BaseException:
                    barrier.abort()
                    raise
                safe, reach = safe_job.result(), reach_job.result()
        self.assertEqual((len(safe), len(reach)), (1, 1))
        safe, reach = safe[0], reach[0]
        self.assertEqual((safe["exit"], reach["exit"]), (0, 0))
        for row in (safe, reach):
            self.assertTrue(row["accepted"])
            self.assertFalse(row["reuse"])
            self.assertEqual(row["cleanup"], "complete")
            self.assertIsNone(row["endpoint"])
            self.assertGreater(row["pgid"], 0)
            self.assertTrue(Path(row["logPath"]).is_file())
        self.assertNotEqual(safe["pgid"], reach["pgid"])
        self.assertNotEqual(safe["cwd"], reach["cwd"])
        self.assertNotEqual(safe["logPath"], reach["logPath"])
        self.assertLess(max(safe["started"], reach["started"]), min(safe["ended"], reach["ended"]),
                        "the two searches did not overlap")
        self.assertEqual(safe["engine"], "veil")
        self.assertGreater(safe["state_count"], 0)
        self.assertIn(reach["engine"], ("rust", "veil"))
        self.assertGreaterEqual(reach["witness_depth"], 1)
        self.assertLessEqual(reach["witness_depth"], 8)
        safe_text = (self.evidence / "safe-attempt1.log").read_text()
        reach_text = (self.evidence / "reach-attempt1.log").read_text()
        self.assertNotIn("violated safe:", safe_text)
        self.assertIsNone(safe["seed"])
        self.assertEqual(reach["state_count"], reach["witness_depth"] + 1)
        if reach["engine"] == "rust":
            self.assertEqual(reach["seed"], 42)
            wire_engine, wire_seed = "simulator", ", seed 42"
        else:
            self.assertIsNone(reach["seed"])
            wire_engine, wire_seed = "veil", ""
        for row, text, prefix, suffix in (
                (safe, safe_text, "holds safe: veil", ""),
                (reach, reach_text, f"violated neverReturn: {wire_engine}", wire_seed)):
            count = row["state_count"]
            states = "state" if count == 1 else "states"
            result = f"{prefix}, {count} {states}{suffix}"
            self.assertEqual([line for line in text.splitlines()
                              if line.startswith(("holds ", "violated "))], [result])
            self.assertTrue(Path(row["stdout"]).read_bytes().endswith((result + "\n").encode()))
        print(json.dumps({"purpose": purpose, "safe": safe, "reach": reach}), flush=True)
        self.assertEqual(snapshot(*watched), before, "project output grew")


def suites(cheap):
    loader = unittest.TestLoader()
    classes = [ArgvAndAllocation, Classification, SupervisedAttempts, RunDirectoryResolution,
               ManyConcurrentCallers, CheckWiring, NativeCases, FormalCaseHistory]
    if not cheap:
        classes.append(RealParallelVerification)
    suite = unittest.TestSuite()
    for cls in classes:
        suite.addTests(loader.loadTestsFromTestCase(cls))
    return suite


def load_tests(loader, tests, pattern):
    return suites(cheap=False)


def main(argv):
    cheap = "--cheap" in argv
    try:
        executable = None if os.environ.get("RAVEN_RUN_DIR") else reexec_raven(ROOT)
        mode, run = prepare_run_dir(ROOT, os.environ, executable is not None, lambda: raven_home(ROOT))
        if mode == "raven":
            result = subprocess.run([str(executable), "builds", "run", "--", sys.executable, "-B",
                                     str(Path(__file__).resolve()), *argv], cwd=ROOT)
            return result.returncode
    except (OSError, ValueError) as exc:
        print(f"cannot prepare retrieval test run: {exc}", file=sys.stderr)
        return 1
    created = mode == "created"
    if created:
        os.environ["RAVEN_RUN_DIR"] = str(run)
    try:
        result = unittest.TextTestRunner(verbosity=2).run(suites(cheap))
        return 0 if result.wasSuccessful() else 1
    finally:
        if created:
            os.environ.pop("RAVEN_RUN_DIR", None)
            shutil.rmtree(run, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
