#!/usr/bin/env python3
"""Controls of the process ownership and the verdicts of the delegate, GraphQL
and passkey harnesses.

usage: adapters_test.py

Each harness is loaded as a module and driven through its own adapter against
private synthetic children. No noko binary, network beyond loopback or user
data is used. Every verdict is a unittest call, so -O removes none.
tests/one_shot_test.py controls the shared host itself.
"""
import contextlib
import fcntl
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.append(str(HERE.parent / "scripts"))
import clean_tests  # noqa: E402
import mutant_tests  # noqa: E402
import one_shot  # noqa: E402
import owned  # noqa: E402
import verdicts  # noqa: E402
from verdicts import Rejected  # noqa: E402

SCRATCH = Path(os.path.realpath(tempfile.mkdtemp(prefix="adapters-test.")))


def load(name, relative, argv=()):
    """A harness as a module. Its scratch goes below SCRATCH."""
    simulation = types.ModuleType("noko_simulation")
    simulation.run_dir = lambda _root: SCRATCH
    spec = importlib.util.spec_from_file_location(name, HERE / relative)
    module = importlib.util.module_from_spec(spec)
    sys.modules["noko_simulation"] = simulation
    try:
        with mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": str(SCRATCH)}), \
                mock.patch.object(sys, "argv", [relative, *argv]):
            spec.loader.exec_module(module)
    finally:
        del sys.modules["noko_simulation"]
    return module


def script(folder, body, name="child"):
    """A private executable that runs body."""
    path = Path(folder) / name
    head = f"#!{sys.executable}" if len(sys.executable) < 100 and " " not in sys.executable else \
        f'#!/bin/sh\n"exec" "{sys.executable}" "$0" "$@"'
    path.write_text(f"{head}\n{body}", encoding="utf-8")
    path.chmod(0o700)
    return path


# A one-shot host whose behaviour is in <itself>.mode. "ok" floods stderr with
# more than a pipe holds before it replies and keeps what it was sent in
# <itself>.got. "leakline" and "leakreply" write the synthetic key of their
# environment as the announcement or inside a reply; called as `config`, a
# leaking one writes it as a command does.
HOST = r"""
import os, signal, socket, sys, time
mode = open(os.path.abspath(sys.argv[0]) + ".mode").read()
sys.stdin.readline()
def say(text):
    sys.stdout.write(text)
    sys.stdout.flush()
key = os.environ.get("ANTHROPIC_API_KEY", "")
if sys.argv[1:2] == ["config"]:
    sys.stderr.write(key)
    sys.exit(1)
if mode == "leakline":
    say("http://" + key + "\n"); time.sleep(120)
if mode == "partial":
    say("http://127"); time.sleep(120)
if mode == "eof":
    say("http://127"); sys.exit(1)
if mode == "badport":
    say("http://127.0.0.1:70000/graphql\n"); time.sleep(120)
server = socket.socket()
server.bind(("127.0.0.1", 0))
port = server.getsockname()[1]
if mode == "refused":
    server.close()
else:
    server.listen(1)
    server.settimeout(60)
signal.signal(signal.SIGTERM, lambda *_: os._exit(143))
say("http://127.0.0.1:%d/graphql\n" % port)
if mode in ("refused", "idle"):
    time.sleep(120)
connection, _ = server.accept()
request = b""
while b"\r\n\r\n" not in request:
    chunk = connection.recv(65536)
    if not chunk:
        break
    request += chunk
with open(os.path.abspath(sys.argv[0]) + ".got", "wb") as got:
    got.write(request)
if not request:
    sys.exit(0)
head, _, body = request.partition(b"\r\n\r\n")
length = [int(line.split(b":")[1]) for line in head.split(b"\r\n") if line.startswith(b"Content-Length:")]
while length and len(body) < length[0]:
    body += connection.recv(65536)
sys.stderr.write("e" * (1 << 20))
sys.stderr.flush()
reply = b'{"data":{}}'
if mode == "leakreply":
    reply = b'{"data":{"leak":"%s"}}' % key.encode()
if mode == "cut":
    connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n" + reply)
    connection.close()
    sys.exit(0)
connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(reply) + reply)
connection.close()
"""
BROKEN = ("partial", "eof", "badport")


class Adapter(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(dir=SCRATCH))
        self.binary = script(self.folder, HOST)
        self.launched = len(one_shot.HOSTS)
        self.addCleanup(one_shot.close_all)

    def mode(self, mode):
        Path(f"{self.binary}.mode").write_text(mode)
        return 5.0 if mode == "partial" else 60.0

    def hosts(self):
        return one_shot.HOSTS[self.launched:]

    def assert_collected(self, count):
        self.assertEqual(len(self.hosts()), count)
        for host in self.hosts():
            self.assertTrue(host.collected)
            self.assertIsNotNone(host.proc.returncode)
            for stream in (host.proc.stdout, host.proc.stderr):
                self.assertTrue(stream is None or stream.closed)


class Callers(Adapter):
    """Every harness with its own Host: a broken announcement is a finite
    failure, a complete exchange under stderr pressure passes."""

    def drive(self, module, launch):
        for mode in (*BROKEN, "ok"):
            with self.subTest(mode=mode), mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)):
                self.launched = len(one_shot.HOSTS)
                module.FAILURES.clear()
                host = launch()
                if mode in BROKEN:
                    self.assertIsNone(host.port)
                else:
                    reply = host.post('{"query":"{ x }"}')
                    self.assertIn(b'{"data":{}}', reply)
                    self.assertIsNone(host.failed)
                host.finish()
                self.assert_collected(1)
                if mode == "ok":
                    self.assertEqual(module.FAILURES, [])

    def drive_broken_exchanges(self, serve_once, failures):
        """A connection that fails and a reply that is cut are failures."""
        for mode in ("refused", "cut"):
            with self.subTest(mode=mode):
                self.mode(mode)
                self.launched = len(one_shot.HOSTS)
                failures.clear()
                serve_once(lambda host: host.post("{}"))
                self.assertTrue(any("the exchange" in failure for failure in failures), failures)
                self.assert_collected(1)

    def test_configuration(self):
        module = load("configuration_check", "graphql_configuration/check.py", [sys.executable])
        self.drive(module, lambda: module.Host(self.binary, [], self.folder / "root"))

    def test_control(self):
        module = load("control_check", "graphql_control/check.py", [sys.executable])
        self.drive(module, lambda: module.Host(self.binary, []))

    def test_runtime(self):
        module = load("runtime_check", "graphql_runtime/check.py")
        self.drive(module, lambda: module.Host(self.binary, self.folder, 1, module.token()))
        self.mode("badport")
        self.launched = len(one_shot.HOSTS)
        with self.assertRaises(owned.RaceFailed):
            module.serve_once(self.binary, self.folder, 1, lambda _host: self.fail("a broken host was used"))
        self.assert_collected(1)
        self.drive_broken_exchanges(lambda send: module.serve_once(self.binary, self.folder, 1, send), module.FAILURES)

    def test_work(self):
        module = load("work_check", "graphql_work/check.py")
        self.drive(module, lambda: module.Host(self.binary, self.folder, "topic:a", module.token()))
        self.mode("eof")
        self.launched = len(one_shot.HOSTS)
        with self.assertRaises(owned.RaceFailed):
            module.serve_once(self.binary, self.folder, "topic:a", lambda _host: self.fail("a broken host was used"))
        self.assert_collected(1)
        self.drive_broken_exchanges(lambda send: module.serve_once(self.binary, self.folder, "topic:a", send),
                                    module.FAILURES)


class Owner(Adapter):
    """tests/graphql_configuration_owner: two live hosts."""

    def setUp(self):
        super().setUp()
        self.module = load("owner_check", "graphql_configuration_owner/check.py")
        with mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": str(SCRATCH)}):
            self.env = self.module.Env(self.binary)

    def test_a_valid_exchange_and_broken_announcements(self):
        self.mode("ok")
        self.assertEqual(self.env.ask([], "{ x }"), {"data": {}})
        for mode in BROKEN:
            with self.subTest(mode=mode), mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)):
                with self.assertRaisesRegex(owned.RaceFailed, "server did not start"):
                    self.env.serve([])
        self.assert_collected(1 + len(BROKEN))

    def test_a_failed_second_launch_and_a_failed_exchange_reap_every_host(self):
        self.mode("ok")
        serve, calls = self.env.serve, []

        def second_fails(args):
            calls.append(args)
            if len(calls) == 2:
                raise OSError("synthetic launch failure")
            return serve(args)

        with mock.patch.object(self.env, "serve", second_fails), self.assertRaises(OSError):
            self.env.contend("field", "{ x }")
        self.assert_collected(1)
        self.launched = len(one_shot.HOSTS)
        with mock.patch.object(self.env, "post", side_effect=OSError("synthetic exchange failure")), \
                self.assertRaises(OSError):
            self.env.contend("field", "{ x }")
        self.assert_collected(2)


class Appearance(Adapter):
    """tests/graphql_configuration: the race verdict and its ownership."""

    def setUp(self):
        super().setUp()
        self.module = load("appearance_check", "graphql_configuration/check.py", [sys.executable])
        self.race = self.module.appearance_race

    def served(self, status, text):
        try:
            return status, text, json.loads(text)
        except ValueError:
            return status, text, None

    def test_only_one_success_and_one_documented_refusal_pass(self):
        view = self.module.view(2, "dark")
        won = self.served(200, json.dumps({"data": {"updateAppearanceConfiguration": view}}))
        lost = self.served(200, self.race.FAILURE_BODY)
        absent = self.served(None, "")
        malformed = self.served(200, '{"data":{"updateAppearanceConfiguration":null}}')
        views = [view, view]
        self.assertEqual(self.race.two_hosts([won, lost], views), 0)
        self.assertEqual(self.race.two_hosts([lost, won], views), 1)
        for other in (absent, malformed, won, self.served(500, self.race.FAILURE_BODY)):
            self.assertIsNone(self.race.two_hosts([won, other], views), other)
        self.assertIsNone(self.race.two_hosts([lost, lost], views))
        done = (0, "updated run_store; revision 2\n", "")
        for refusal in self.race.CLI_REFUSALS:
            self.assertEqual(self.race.host_and_cli(won, refusal, view), "graphql")
        self.assertEqual(self.race.host_and_cli(lost, done, view), "cli")
        unrelated = (1, "", "noko: error: config.set: input or output error\n")
        for served, command in ((won, unrelated), (won, done), (absent, done), (malformed, done),
                                (lost, self.race.CLI_REFUSALS[0])):
            self.assertIsNone(self.race.host_and_cli(served, command, view), (served, command))

    def test_a_raised_worker_fails_the_race_after_both_ran(self):
        ran = []

        def broken():
            raise OSError("synthetic worker failure")

        with self.assertRaisesRegex(owned.RaceFailed, "synthetic worker failure"):
            self.module.together([], broken, lambda: ran.append(1))
        self.assertEqual(ran, [1])

    def store(self):
        return self.module.Store(self.binary, image=b"format=1\nrevision=1\n")

    def assert_unlocked(self, store):
        descriptor = os.open(store.root / "dev", os.O_RDONLY)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(descriptor)

    def test_a_failed_second_launch_or_connect_leaves_nothing(self):
        self.mode("ok")
        store = self.store()
        with mock.patch.object(self.module, "Store", return_value=store):
            first = store.serve
            calls = []

            def second_fails(*args, **kwargs):
                calls.append(args)
                if len(calls) == 2:
                    raise OSError("synthetic launch failure")
                return first(*args, **kwargs)

            with mock.patch.object(store, "serve", second_fails), self.assertRaises(OSError):
                self.module.two_hosts(self.binary)
        self.assert_collected(1)
        with mock.patch.object(store, "serve", side_effect=OSError("synthetic launch failure")), \
                self.assertRaises(OSError):
            self.module.busy(store)
        self.assert_unlocked(store)
        self.mode("refused")
        self.launched = len(one_shot.HOSTS)
        self.module.FAILURES.clear()
        status, text, doc = self.module.ask(store.serve("read"), "{ x }")
        self.assertEqual((status, doc), (None, None))
        self.assertTrue(any("exchange failed" in failure for failure in self.module.FAILURES))
        for host in self.hosts():
            self.assertNotIn(host.token, repr(self.module.FAILURES))
        self.assert_collected(1)

    def test_each_raw_probe_requires_its_first_connection(self):
        store = self.store()
        before = self.module.tree(store.root)
        for label, raw in self.module.RAW_PROBES:
            for mode in ("refused", "ok"):
                with self.subTest(label=label, mode=mode), \
                        mock.patch.object(owned, "settle", wraps=owned.settle) as settle:
                    self.mode(mode)
                    self.launched = len(one_shot.HOSTS)
                    self.module.FAILURES.clear()
                    self.module.raw_probe(store, label, raw, before)
                    self.assert_collected(1)
                    self.assertEqual(settle.call_count, 1)
                    [host] = self.hosts()
                    if mode == "refused":
                        self.assertTrue(any(failure.startswith(f"{label}: the exchange failed: no connection")
                                            for failure in self.module.FAILURES), self.module.FAILURES)
                    else:
                        self.assertEqual(self.module.FAILURES, [])
                        self.assertEqual(host.proc.returncode, 0)
                        self.assertEqual(Path(f"{self.binary}.got").read_bytes(), raw)

    def reported(self, action):
        """What action printed, and the failures that it recorded."""
        out, err = io.StringIO(), io.StringIO()
        self.module.FAILURES.clear()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            action()
        return out.getvalue() + err.getvalue() + repr(self.module.FAILURES)

    def assert_withheld(self, text):
        self.assertTrue(self.module.FAILURES)
        self.assertNotIn(self.module.SECRET, text)
        for host in self.hosts():
            self.assertNotIn(host.token, text)
            self.assertTrue(host.collected)

    def test_a_marker_in_an_announcement_or_a_race_reply_is_not_repeated(self):
        store = self.store()
        self.mode("leakline")
        self.assert_withheld(self.reported(
            lambda: self.module.ask(store.serve("read"), "{ x }")))
        self.assertIn("no announced URL", self.module.FAILURES)
        self.mode("leakreply")
        for race, label in ((lambda: self.module.two_hosts(self.binary), "two writers: "),
                            (lambda: self.module.host_and_cli(self.binary, 0), "writer against set 0: ")):
            with self.subTest(label=label), mock.patch.object(self.module, "Store", return_value=store):
                text = self.reported(race)
                self.assert_withheld(text)
                self.assertTrue(any(failure.startswith(label) for failure in self.module.FAILURES), text)
                self.assertIn(self.module.WITHHELD, text)
        self.mode("ok")
        answers = []
        self.reported(lambda: answers.append(self.module.ask(store.serve("read"), "{ x }")))
        self.assertEqual(answers, [(200, '{"data":{}}', {"data": {}})])
        self.assertEqual(self.module.FAILURES, [])


class Control(Adapter):
    """tests/graphql_control: a held host and idle signals."""

    def setUp(self):
        super().setUp()
        self.module = load("control_held", "graphql_control/check.py", [sys.executable])

    def test_a_failed_competing_exchange_leaves_no_host(self):
        self.mode("ok")
        module, binary = self.module, self.binary
        served = []

        class Stub:
            store = self.folder

            def revision(self):
                return "1"

            def launches(self):
                return []

            def serve(self, _allow, _revision):
                host = module.Host(binary, [])
                if served:
                    host.post = mock.Mock(side_effect=OSError("synthetic exchange failure"))
                served.append(host)
                return host

        with self.assertRaises(OSError):
            module.competing_write(Stub(), "control")
        self.assert_collected(2)

    def test_an_idle_host_ends_on_the_signal(self):
        self.mode("idle")
        self.module.idle_signal(self.module.Host(self.binary, []), signal.SIGTERM, 143, "control")
        self.assertEqual(self.module.FAILURES, [])
        self.assert_collected(1)


# `noko serve` for tests/web_auth_accounts: the file mode in its folder decides.
SERVE = r"""
import os, sys, time
mode = open("mode").read()
if mode == "stall":
    sys.stdout.write("http://127.0.0.1:12"); sys.stdout.flush(); time.sleep(120)
sys.stderr.write("e" * (1 << 20))
sys.stdout.write("http://127.0.0.1:%s\n" % ("70000" if mode == "badport" else "12"))
sys.stdout.flush()
time.sleep(120)
"""


class Passkey(unittest.TestCase):
    def test_a_stalled_second_start_is_reaped_and_recovers_on_the_same_store(self):
        module = load("passkey_e2e", "web_auth_accounts/e2e.py")
        work = Path(tempfile.mkdtemp(dir=SCRATCH))
        binary = str(script(work, SERVE))
        first, second = module.Fixture(binary, "", work, "one"), module.Fixture(binary, "", work, "two")
        self.addCleanup(module.stop_all, [first, second])
        (first.root / "mode").write_text("ready")
        first.start()
        live = first.process
        for mode in ("stall", "badport"):
            (second.root / "mode").write_text(mode)
            with mock.patch.object(module, "START_SECONDS", 20.0), \
                    mock.patch.object(module.owned, "reap", wraps=owned.reap) as reaped, \
                    self.assertRaises(owned.NotReady):
                second.start()
            self.assertIsNone(second.process)
            [child] = reaped.call_args.args[0]
            self.assertIsNotNone(child.returncode)
            self.assertTrue(child.stdout.closed)
        module.stop_all([first, second])
        self.assertIsNotNone(live.returncode)
        self.assertTrue(live.stdout.closed)
        store = second.store
        (second.root / "mode").write_text("ready")
        second.start()
        self.assertEqual((second.port, second.store), (12, store))


class Delegate(unittest.TestCase):
    """tests/delegate_agents: command and fixture custody, bounded lines and the
    gate's case selection."""

    def setUp(self):
        self.module = load("delegate_check", "delegate_agents/check.py")
        self.module.RUN = Path(tempfile.mkdtemp(dir=SCRATCH))
        self.addCleanup(self.module.cleanup)

    def world(self):
        return self.module.World("w")

    def fixture(self, world, agent):
        process = subprocess.Popen([str(agent.exe)], env=world.env(), cwd=world.work, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        world.processes.append(process)
        try:
            process.stdin.write(b"{}\n")
            process.stdin.close()
        except BrokenPipeError:
            pass
        process.stdin = None
        return process

    def test_cleanup_ends_fixtures_and_signals_no_logged_number(self):
        world = self.world()
        agent = self.module.Agent(world, "claude", "stall_with_child", db=False)
        unrelated = subprocess.Popen(["/bin/sleep", "120"], start_new_session=True)
        self.addCleanup(owned.reap, [unrelated], 0.0)
        # A logged number that another group has since been given.
        Path(f"{agent.exe}.obs").write_text(json.dumps({"pgid": unrelated.pid, "pid": unrelated.pid}) + "\n")
        process = self.fixture(world, agent)
        self.assertTrue(self.module.wait(lambda: any("child" in r for r in agent.records())))
        self.assertFalse(agent.ended(0.2))
        with mock.patch.object(os, "kill", wraps=os.kill) as kill, \
                mock.patch.object(os, "killpg", wraps=os.killpg) as killpg, \
                mock.patch.object(owned, "settle", wraps=owned.settle) as settle:
            self.assertEqual(world.close(), [])
            self.assertEqual(world.close(), [])
        self.assertEqual(killpg.call_count, 0)
        self.assertLessEqual({call.args[0] for call in kill.call_args_list}, {process.pid})
        self.assertEqual([call.args[0] for call in settle.call_args_list], [process])
        self.assertIsNone(unrelated.poll())
        self.assertTrue(agent.ended(1.0))

    def test_a_death_before_the_child_is_logged_and_a_late_start_leave_nothing(self):
        world = self.world()
        agent = self.module.Agent(world, "claude", "die_before_note", db=False)
        process = self.fixture(world, agent)
        self.assertEqual(process.wait(timeout=60), 9)
        self.assertFalse(any("child" in r for r in agent.records()))
        self.assertFalse(agent.ended(0.2), "the unlogged child holds no lock")
        self.assertEqual(world.close(), [])
        self.assertTrue(agent.ended(1.0))
        launches = len(agent.launches())
        late = self.fixture(world, agent)
        self.assertEqual(late.wait(timeout=60), 143)
        self.assertEqual(len(agent.launches()), launches)

    def test_every_broken_line_fails_in_time_and_is_reaped(self):
        world = self.world()
        write = "import sys, time; sys.stderr.write({!r}); sys.stderr.flush(); {}"
        for out, then, seconds in (("", "time.sleep(120)", 5.0), ("Drone: a", "time.sleep(120)", 5.0),
                                   ("Drone: a", "sys.exit(0)", 60.0), ("a" * 5000 + "\n", "time.sleep(120)", 60.0)):
            with self.subTest(out=out[:20], then=then), mock.patch.object(self.module, "LINE_SECONDS", seconds):
                process = world.start(sys.executable, "-B", "-c", write.format(out, then))
                with self.assertRaises(owned.NotReady):
                    world.line(process)
                self.assertNotIn(process, world.processes)
                self.assertIsNotNone(process.returncode)
                self.assertTrue(process.stdout.closed and process.stderr.closed)
        process = world.start(sys.executable, "-B", "-c", write.format("Drone: a\nrest\n", "sys.exit(0)"))
        self.assertEqual(self.module.drone_of(world.line(process)), "a")
        self.assertEqual(world.finish(process).stderr, b"rest\n")

    def test_the_gate_runs_every_case_or_refuses(self):
        module = self.module
        empty = Path(tempfile.mkdtemp(dir=SCRATCH))
        binary = sys.executable
        run, binaries, names = module.arguments([str(empty), binary, ""], {})
        self.assertEqual((run, len(binaries), names), (empty, 1, list(module.CASES)))
        self.assertEqual(len(names), 15)
        self.assertEqual(module.arguments(["--cases", "D4,D7", str(empty), binary], {})[2], ["D4", "D7"])
        dirty = Path(tempfile.mkdtemp(dir=SCRATCH))
        (dirty / "left").write_text("")
        for argv, environ in (([str(empty), binary], {"NOKO_DELEGATE_CASES": "D4"}),
                              (["--cases", "D4,D4", str(empty), binary], {}),
                              (["--cases", "D14", str(empty), binary], {}),
                              (["--cases", "", str(empty), binary], {}),
                              ([str(empty)], {}), ([str(empty), ""], {}),
                              ([str(empty), str(empty / "absent")], {}), ([str(dirty), binary], {})):
            with self.subTest(argv=argv, environ=environ), self.assertRaises(Rejected):
                module.arguments(argv, environ)

    def test_a_case_that_does_not_complete_fails_the_run(self):
        module = self.module

        def raises(_binary, _tag):
            raise OSError("synthetic case failure")

        for case, want in ((lambda _binary, _tag: module.check(True, "fine"), 0), (raises, 3)):
            module.failures.clear()
            module.invalid.clear()
            run = Path(tempfile.mkdtemp(dir=SCRATCH))
            with mock.patch.dict(module.CASES, {"D4": case}):
                self.assertEqual(module.main(["--cases", "D4", str(run), sys.executable], {}), want)
        self.assertIn("every case completed", module.failures)


# `noko send` for case D16. Its modes are files in its folder.
SEND = r"""
import fcntl, os, signal, sys, time
home = os.path.dirname(os.path.abspath(sys.argv[0]))
def first(name):
    try:
        os.close(os.open(os.path.join(home, name), os.O_CREAT | os.O_EXCL, 0o600))
        return True
    except FileExistsError:
        return False
def mode(name):
    return os.path.exists(os.path.join(home, name))
if sys.argv[1:] == ["send", "--serve", "--once"]:
    sys.exit(0)
if sys.argv[1:] == ["send", "--serve"]:
    held = open(os.path.join(home, "host.lock"), "a")
    try:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit("noko: send: a send host is already running")
    # Hosts run one after another, so this count is not raced.
    number = 1 + len([f for f in os.listdir(home) if f.startswith("host-")])
    first("host-%d" % number)
    signal.signal(signal.SIGINT, lambda *_: os._exit(0))
    if mode("host_fails") and number == 3:
        sys.stderr.write("noko: send: host"); sys.stderr.flush(); time.sleep(120)
    sys.stderr.write("noko: send: host ready\n"); sys.stderr.flush(); time.sleep(120)
with open(os.path.join(home, "sends"), "a") as log:
    log.write("x")
if mode("sender_fails") and first("failed"):
    sys.stdout.write("not json")
else:
    sys.stdout.write('{"drone_id":"d"}')
"""


class Senders(unittest.TestCase):
    """Case D16 of tests/delegate_agents: whatever fails, its senders are joined
    and its hosts collected before it returns."""

    def setUp(self):
        self.module = load("delegate_senders", "delegate_agents/check.py")
        self.module.RUN = Path(tempfile.mkdtemp(dir=SCRATCH))
        self.addCleanup(self.module.cleanup)
        self.folder = Path(tempfile.mkdtemp(dir=SCRATCH))
        self.binary = script(self.folder, SEND)
        self.threads = []

    def thread(self, **kwargs):
        self.threads.append(threading.Thread(**kwargs))
        return self.threads[-1]

    def assert_quiet(self):
        self.assertFalse(any(thread.is_alive() for thread in self.threads))
        self.assertEqual([p for world in self.module.worlds for p in world.processes], [])
        sends = self.folder / "sends"
        size = sends.stat().st_size if sends.exists() else 0
        time.sleep(0.5)
        self.assertEqual(sends.stat().st_size if sends.exists() else 0, size)

    def test_a_sender_that_cannot_start_stops_the_first(self):
        def second_fails(**kwargs):
            if self.threads:
                raise RuntimeError("synthetic start failure")
            return self.thread(**kwargs)

        with self.assertRaisesRegex(RuntimeError, "synthetic start failure"):
            self.module.d16(self.binary, "a", thread_factory=second_fails)
        self.assert_quiet()

    def test_a_sender_that_raises_fails_the_case(self):
        (self.folder / "sender_fails").write_text("")
        self.module.d16(self.binary, "b", thread_factory=self.thread)
        self.assertIn("D16 no sender raised", self.module.failures)
        self.assertTrue(self.module.invalid)
        self.assert_quiet()

    def test_a_host_that_stalls_mid_loop_stops_the_senders(self):
        (self.folder / "host_fails").write_text("")
        with mock.patch.object(self.module, "LINE_SECONDS", 20.0), self.assertRaises(owned.NotReady):
            self.module.d16(self.binary, "c", thread_factory=self.thread)
        self.assert_quiet()


# `noko send` for case D4: its mode says what it records and when.
ONE_SEND = r"""
import os, signal, sqlite3, subprocess, sys
mode = open(os.path.abspath(sys.argv[0]) + ".mode").read()
if mode == "signal":
    os.kill(os.getpid(), signal.SIGKILL)
agent = sys.argv[sys.argv.index("--executable") + 1]
store = os.path.join(os.environ["HOME"], ".noko", "nokoapp", "drones")
os.makedirs(store, mode=0o700)
db = sqlite3.connect(os.path.join(store, "drones.db"), isolation_level=None)
db.execute("CREATE TABLE drones (id TEXT, state INTEGER, reason TEXT, answer BLOB)")
starting = "INSERT INTO drones VALUES ('d1', 1, '', x'')"
sys.stderr.write("Drone: d1\n")
sys.stderr.flush()
if mode == "clean":
    db.execute(starting)
if mode != "unlaunched":
    subprocess.run([agent], input=b"{}\n", capture_output=True, timeout=60, check=True)
if mode == "clean":
    db.execute("UPDATE drones SET state=3")
    sys.exit(0)
db.execute(starting)
db.close()
if mode == "unread":
    with open(os.path.join(store, "drones.db"), "wb") as broken:
        broken.write(b"not a database " * 100)
sys.exit(1)
"""


class Mutations(unittest.TestCase):
    """The verdicts of tests/delegate_agents/mutations.py."""

    def setUp(self):
        self.module = load("delegate_mutations", "delegate_agents/mutations.py")

    def control(self, name):
        """(case, diagnostic, witness) of the CLI control of a mutant."""
        [(_, _, controls)] = [mutant for mutant in self.module.MUTANTS if mutant[0].startswith(name + " ")]
        [control] = [control for control in controls if control[0] == "cli"]
        return control[1:]

    def d4(self, mode):
        """(exit status, output) of the real targeted D4 runner."""
        runner = load("delegate_targeted", "delegate_agents/check.py")
        folder = Path(tempfile.mkdtemp(dir=SCRATCH))
        binary = script(folder, ONE_SEND, "noko")
        Path(f"{binary}.mode").write_text(mode)
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = runner.main(["--cases", "D4", str(folder / "run"), str(binary)], {})
        return code, out.getvalue()

    def assert_rejected(self, name, code, output):
        with self.assertRaises(Rejected, msg=(name, code, output[-2000:])):
            self.module.cli_killed(name, *self.control(name), code, output)

    def test_only_a_completed_late_insert_kills_the_first_mutant(self):
        code, output = self.d4("late")
        self.assertEqual(code, 1, output)
        self.module.cli_killed("M1", *self.control("M1"), code, output)
        for mode, want in (("clean", 0), ("signal", 3), ("unlaunched", 1), ("unread", 3)):
            with self.subTest(mode=mode):
                got, text = self.d4(mode)
                self.assertEqual(got, want, text)
                self.assert_rejected("M1", got, text)
                # Nor with the exit status that a kill has.
                self.assert_rejected("M1", 1, text)
        with mock.patch.object(owned, "wait_unlocked", side_effect=owned.RaceFailed("synthetic cleanup failure")):
            got, text = self.d4("late")
        self.assertEqual(got, 3, text)
        self.assert_rejected("M1", 1, text)
        lines = output.splitlines()
        [final] = [line for line in lines if line.startswith(self.module.RECORD)]
        empty = json.loads(final[len(self.module.RECORD):])
        empty["completed"] = []
        for broken in (lines[:-1], [*lines, final], [*lines, "later output"],
                       [*lines[:-1], self.module.RECORD + json.dumps(empty)],
                       [*lines[:-1], self.module.RECORD + "{"]):
            self.assert_rejected("M1", 1, "\n".join(broken))
        for status in (0, -11, 3):
            self.assert_rejected("M1", status, output)

    def test_the_other_cli_kills_need_the_behaviour_of_their_mutation(self):
        row = {"id": "d", "state": 3, "reason": "", "length": 1048576}
        cases = {
            "M2": ({"code": 0, "state": "Queued", "reason": "owner_lost"},
                   [{"code": 1, "state": None, "reason": None}, {"code": 0, "state": "Unknown", "reason": "other"}]),
            "M3": ({"rows": [row]}, [{"rows": []}, {"rows": [dict(row, state=5)]}, {"rows": [dict(row, length=None)]}]),
            "M5": ({"code": 1, "stdout": "Status: Running\n"},
                   [{"code": 1, "stdout": ""}, {"code": 1, "stdout": "Status: Cancelled\n"}]),
            "M6": ({"code": 0, "warned": False}, [{"code": 1, "warned": False}, {"code": 0, "warned": True}]),
        }
        for name, (real, others) in cases.items():
            case, diagnostic, witness = self.control(name)

            def output(observed, failed=diagnostic):
                runner = load("delegate_record", "delegate_agents/check.py")
                with contextlib.redirect_stdout(io.StringIO()):
                    runner.check(False, failed, observed=observed)
                return runner.record([[case, "b0"]], [[case, "b0"]], 1)

            with self.subTest(name=name):
                self.module.cli_killed(name, case, diagnostic, witness, 1, output(real))
                for observed in (*others, None, {}):
                    self.assert_rejected(name, 1, output(observed))
                self.assert_rejected(name, 1, output(real, f"{case} raised"))
                self.assert_rejected(name, 1, f"FAIL: {diagnostic} {real}\ndelegate_agents: 1 checks, 1 failures")

    def test_a_missing_anchor_and_a_bad_build_are_refused(self):
        source = Path(tempfile.mkdtemp(dir=SCRATCH)) / "source"
        source.write_text("a a")
        for anchor in ("b", "a"):
            with self.assertRaises(Rejected):
                verdicts.replace_once(source, anchor, "c", "M")
        with self.assertRaises(Rejected):
            verdicts.succeeded("M build", 1, "error")

    def test_native_kills_name_their_test_and_diagnostic_and_build_once(self):
        calls = []
        ended = "Test #1 p.target changed state to Failed.\nM2 a step into Queued\nFinished 1 test in 1ms."

        def run(argv, _cwd):
            calls.append(argv[1])
            return (0, "") if argv[1] == "build" else (1, ended)

        mutants = mutant_tests.Mutants(run)
        for _ in range(2):
            self.module.unit_killed(mutants, "one", ".", "p", "p.target", "M2 a step into Queued", "binary")
        self.assertEqual(calls.count("build"), 1)
        self.module.unit_killed(mutants, "two", ".", "p", "p.target", "M2 a step into Queued", "other")
        self.assertEqual(calls.count("build"), 2, "a variant used another variant's binary")
        with self.assertRaises(Rejected):
            self.module.unit_killed(mutants, "one", ".", "p", "p.target", "another diagnostic", "binary")

    def test_kept_clean_binaries_are_not_compiled_again(self):
        suite = Path(tempfile.mkdtemp(dir=SCRATCH))
        for file in ("delegate-tests", "delegatestore-tests"):
            (suite / file).write_text("")
        passed = "Test #1 {} changed state to Successful.\nFinished 1 test in 1ms."

        def run(argv, _cwd):
            return 0, passed.format(argv[1].removeprefix("-tests:"))

        clean = clean_tests.CleanTests(".", suite / "work", run, suite)
        for package, names in self.module.CLEAN.items():
            for name in names:
                clean.single(package, name)
        clean.expect(self.module.CLEAN)
        self.assertEqual(clean.compiles, [])
        empty = clean_tests.CleanTests(".", suite / "work", run, suite / "absent")
        with self.assertRaises(Rejected):
            empty.single("delegate", "delegate.test_state_event_table")


if __name__ == "__main__":
    unittest.main()
