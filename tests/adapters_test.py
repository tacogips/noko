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
import hashlib
import importlib.util
import io
import itertools
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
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
    simulation.simulation_dir = lambda *_: SCRATCH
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
if sys.argv[1:3] == ["task", "takeover"]:
    # The client of one takeover: one request, then a token on FD 3.
    sys.stdin.readline()
    port = int(sys.argv[sys.argv.index("--endpoint") + 1].split(":")[2].split("/")[0])
    client = socket.create_connection(("127.0.0.1", port), timeout=30)
    client.sendall(b"POST /graphql HTTP/1.1\r\n\r\n")
    while client.recv(65536):
        pass
    os.write(3, b"t" * 43 + b"\n")
    sys.exit(0)
secret = sys.stdin.readline().strip()
def say(text):
    sys.stdout.write(text)
    sys.stdout.flush()
key = os.environ.get("ANTHROPIC_API_KEY", "")
if sys.argv[1:2] == ["config"]:
    # A command: echoes the private root or a marker, says what its mode names
    # or writes the key.
    if mode == "echoroot":
        say(sys.argv[sys.argv.index("--profile-dir") + 1])
        sys.exit(0)
    if mode == "echomarker":
        sys.stderr.write(os.environ["NOKO_PROFILE"])
        sys.exit(1)
    if mode.startswith("say:"):
        say(mode[4:])
        sys.exit(0)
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
if mode.startswith(("idle124", "disconnect")):
    # One shot without a request, which may write its launch bearer.
    if mode.endswith(" echo"):
        sys.stderr.write(secret)
        sys.stderr.flush()
    if mode.startswith("idle124"):
        os._exit(124)
    connection, _ = server.accept()
    while connection.recv(65536):
        pass
    os._exit(0)
if mode in ("refused", "idle"):
    time.sleep(120)
connection, _ = server.accept()
request = b""
while b"\r\n\r\n" not in request:
    chunk = connection.recv(65536)
    if not chunk:
        break
    request += chunk
head, gap, body = request.partition(b"\r\n\r\n")
length = [int(line.split(b":")[1]) for line in head.split(b"\r\n") if line.startswith(b"Content-Length:")]
while length and len(body) < length[0]:
    chunk = connection.recv(65536)
    if not chunk:
        break
    body += chunk
with open(os.path.abspath(sys.argv[0]) + ".got", "wb") as got:
    got.write(head + gap + body)
if not request:
    sys.exit(0)
if mode == "mute":
    connection.close()
    sys.exit(0)
if mode == "held3":
    # No reply before three complete requests are here at once.
    mark = os.path.abspath(sys.argv[0]) + ".arrived."
    open(mark + str(os.getpid()), "w").close()
    folder, prefix = os.path.split(mark)
    end = time.monotonic() + 30
    while sum(name.startswith(prefix) for name in os.listdir(folder)) < 3:
        if time.monotonic() >= end:
            sys.exit(9)
        time.sleep(0.01)
sys.stderr.write("e" * (1 << 20))
sys.stderr.flush()
reply = b'{"data":{}}'
if os.path.exists(os.path.abspath(sys.argv[0]) + ".reply"):
    reply = open(os.path.abspath(sys.argv[0]) + ".reply", "rb").read()
if mode == "leakreply":
    reply = b'{"data":{"leak":"%s"}}' % key.encode()
status = {"bogus": b"BOGUS", "badcode": b"HTTP/1.1 999 No", "clean401": b"HTTP/1.1 401 No",
          "bearer401": b"HTTP/1.1 401 No", "bearer401err": b"HTTP/1.1 401 No", "cut401": b"HTTP/1.1 401 No",
          "linger401": b"HTTP/1.1 401 No"}.get(mode, b"HTTP/1.1 200 OK")
if mode.startswith("bearer401"):
    [bearer] = [line.split(b" ", 2)[2] for line in head.split(b"\r\n") if line.startswith(b"Authorization: Bearer ")]
    if mode == "bearer401":
        reply = b'{"leak":"%s"}' % bearer
    else:
        sys.stderr.write(bearer.decode())
        sys.stderr.flush()
if mode.startswith("len:"):
    # The same body under the named length fields; TE adds a transfer coding.
    fields = [b"Transfer-Encoding: chunked" if part == "TE" else b"Content-Length: " + part.encode()
              for part in mode[4:].split(",") if part]
    connection.sendall(b"HTTP/1.1 200 OK\r\n" + b"".join(f + b"\r\n" for f in fields) + b"\r\n" + reply)
    connection.close()
    sys.exit(0)
if mode.startswith("cut"):
    connection.sendall(status + b"\r\nContent-Length: 100\r\n\r\n" + reply)
    connection.close()
    sys.exit(0)
connection.sendall(status + b"\r\nContent-Length: %d\r\n\r\n" % len(reply) + reply)
connection.close()
if mode.startswith("linger"):
    time.sleep(120)
"""
BROKEN = ("partial", "eof", "badport")
# The view of a succeeded run 1 as `workflow status` prints it, and what a
# winning `workflow continue` prints for it. Both are written out by hand after
# odin/runhost/report.odin: a key is [serial, step, wave, item, attempt] as
# decimal strings, a digest has 64 hex digits and a terminal names its decisive
# key, its sink and its uncertain keys. The members of CLI_VIEW are in another
# order.
STATUS_VIEW = (
    '{"id":"1","definition":"' + "a1" * 32 + '","policy":"' + "b2" * 32 + '","revision":"7",'
    '"digest":"' + "c3" * 32 + '","used":"2","highest_attempt":"1","active":[],"receipts":['
    '{"key":["1","2","0","0","1"],"revision":"4","disposition":"success","failure":"none",'
    '"output":{"size":"8","hash":"' + "d4" * 32 + '"}},'
    '{"key":["2","2","0","1","1"],"revision":"6","disposition":"success","failure":"none",'
    '"output":{"size":"9","hash":"' + "e5" * 32 + '"}}],'
    '"terminal":{"cause":"succeeded","decisive":["3","3","0","0","1"],'
    '"sink":{"size":"22","hash":"' + "f6" * 32 + '"},"uncertain":[]}}\n')
CLI_VIEW = {
    "terminal": {"uncertain": [], "sink": {"hash": "f6" * 32, "size": "22"}, "decisive": ["3", "3", "0", "0", "1"],
                 "cause": "succeeded"},
    "id": "1", "revision": "7", "digest": "c3" * 32, "definition": "a1" * 32, "policy": "b2" * 32, "used": "2",
    "highest_attempt": "1", "active": [],
    "receipts": [{"revision": "4", "disposition": "success", "failure": "none",
                  "output": {"hash": "d4" * 32, "size": "8"}, "key": ["1", "2", "0", "0", "1"]},
                 {"revision": "6", "disposition": "success", "failure": "none",
                  "output": {"hash": "e5" * 32, "size": "9"}, "key": ["2", "2", "0", "1", "1"]}],
}


def rendered_view(view):
    """Whether view has the members and shapes of a printed finished run."""
    def decimal(value):
        return isinstance(value, str) and re.fullmatch(r"0|[1-9][0-9]*", value) is not None

    def digest(value):
        return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None

    def key(value):
        return isinstance(value, list) and len(value) == 5 and all(map(decimal, value))

    def reference(value):
        return value is None or set(value) == {"size", "hash"} and decimal(value["size"]) and digest(value["hash"])

    def receipt(value):
        return (set(value) == {"key", "revision", "disposition", "failure", "output"} and key(value["key"])
                and decimal(value["revision"]) and reference(value["output"]))

    terminal = view.get("terminal")
    return (set(view) == {"id", "definition", "policy", "revision", "digest", "used", "highest_attempt", "active",
                          "receipts", "terminal"}
            and all(decimal(view[name]) for name in ("id", "revision", "used", "highest_attempt"))
            and all(digest(view[name]) for name in ("definition", "policy", "digest"))
            and bool(view["receipts"]) and all(map(receipt, view["receipts"]))
            and isinstance(terminal, dict) and set(terminal) == {"cause", "decisive", "sink", "uncertain"}
            and (terminal["decisive"] is None or key(terminal["decisive"])) and reference(terminal["sink"])
            and isinstance(terminal["uncertain"], list) and all(map(key, terminal["uncertain"])))


# Why each of BROKEN must fail. A reader that waits for the end of the output
# would report that end for a held prefix, so the cause is judged.
CAUSES = {"partial": "no line in", "eof": "end of output before a line", "badport": "not a loopback URL"}


def lock_held(home):
    """Whether a fixture of this HOME holds its lock now."""
    with open(home / "fixture.lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
    return False


def open_descriptors():
    found = set()
    for descriptor in range(256):
        try:
            os.fstat(descriptor)
        except OSError:
            continue
        found.add(descriptor)
    return found


class Adapter(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(dir=SCRATCH))
        self.binary = script(self.folder, HOST)
        self.launched = len(one_shot.HOSTS)
        self.addCleanup(one_shot.close_all)

    def mode(self, mode):
        Path(f"{self.binary}.mode").write_text(mode)
        return 5.0 if mode == "partial" else 60.0

    @contextlib.contextmanager
    def expire_partial(self, mode):
        """Advance the announcement clock once the held prefix is read."""
        if mode != "partial":
            yield
            return

        reader, reader_os, reader_time = owned.read_line, owned.os, owned.time
        thread = threading.get_ident()
        prefix = b"http://127"
        calls = expiries = 0
        verified = False

        class Proxy:
            def __init__(self, module, **overrides):
                self.module = module
                self.__dict__.update(overrides)

            def __getattr__(self, name):
                return getattr(self.module, name)

        def read_line(stream, seconds=20.0, limit=owned.LINE_LIMIT):
            nonlocal calls, expiries, verified
            if threading.get_ident() != thread:
                return reader(stream, seconds, limit)
            calls += 1
            self.assertEqual(calls, 1)
            self.assertEqual(seconds, 5.0)
            descriptor = stream.fileno()
            seen = bytearray()
            started = None

            def read(fd, size):
                data = reader_os.read(fd, size)
                if fd == descriptor and threading.get_ident() == thread:
                    self.assertTrue(data, "partial announcement ended before its deadline")
                    seen.extend(data)
                    self.assertTrue(prefix.startswith(seen), seen)
                    if seen == prefix:
                        self.assertEqual(select.select([descriptor], [], [], 0), ([], [], []))
                return data

            def monotonic():
                nonlocal started, expiries
                now = reader_time.monotonic()
                if threading.get_ident() != thread:
                    return now
                if started is None:
                    started = now
                if seen == prefix:
                    expiries += 1
                    return max(now, started + seconds)
                return now

            try:
                with mock.patch.object(owned, "os", Proxy(reader_os, read=read)), \
                        mock.patch.object(owned, "time", Proxy(reader_time, monotonic=monotonic)):
                    reader(stream, seconds, limit)
            except owned.NotReady as error:
                self.assertEqual(error.read, prefix)
                self.assertFalse(error.ended)
                self.assertEqual(str(error), f"no line in {seconds} seconds, read {prefix!r}")
                self.assertEqual(expiries, 1)
                verified = True
                raise
            self.fail("partial announcement unexpectedly returned a line")

        with mock.patch.object(owned, "read_line", read_line):
            yield
        self.assertEqual(calls, 1)
        self.assertEqual(expiries, 1)
        self.assertTrue(verified)

    def hosts(self):
        return one_shot.HOSTS[self.launched:]

    def assert_collected(self, count):
        self.assertEqual(len(self.hosts()), count)
        for host in self.hosts():
            self.assertTrue(host.collected)
            self.assertIsNotNone(host.proc.returncode)
            for stream in (host.proc.stdout, host.proc.stderr):
                self.assertTrue(stream is None or stream.closed)

    @contextlib.contextmanager
    def spawned(self, count):
        """Every child started inside is collected, with closed pipes. Yields
        them; attempts counts the communicate calls of each and collections
        those that returned. A drain that timed out and was retried is one
        collection."""
        children = []

        class Recorded(subprocess.Popen):
            def __init__(child, *args, **kwargs):
                super().__init__(*args, **kwargs)
                child.attempts = 0
                child.collections = 0
                children.append(child)

            def communicate(child, *args, **kwargs):
                child.attempts += 1
                got = super().communicate(*args, **kwargs)
                child.collections += 1
                return got

        with mock.patch.object(subprocess, "Popen", Recorded):
            yield children
        self.assertEqual(len(children), count)
        for child in children:
            self.assertIsNotNone(child.returncode)
            for stream in (child.stdin, child.stdout, child.stderr):
                self.assertTrue(stream is None or stream.closed)

    def assert_completed_once(self, children):
        self.assertEqual([child.collections for child in children], [1] * len(children))


class Callers(Adapter):
    """Every harness with its own Host: a broken announcement is a finite
    failure, a complete exchange under stderr pressure passes."""

    def drive(self, module, launch):
        for mode in (*BROKEN, "ok"):
            with self.subTest(mode=mode), self.expire_partial(mode), \
                    mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)):
                self.launched = len(one_shot.HOSTS)
                module.FAILURES.clear()
                host = launch()
                if mode in BROKEN:
                    self.assertIsNone(host.port)
                    self.assertRegex(host.failure, CAUSES[mode])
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
            with self.subTest(mode=mode), self.expire_partial(mode), \
                    mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)):
                with self.assertRaisesRegex(owned.RaceFailed, "server did not start.*" + CAUSES[mode]):
                    self.env.serve([])
        self.assert_collected(1 + len(BROKEN))

    def test_only_a_valid_http_status_line_counts(self):
        for mode in ("bogus", "badcode"):
            self.mode(mode)
            with self.subTest(mode=mode), self.assertRaisesRegex(owned.RaceFailed, "no HTTP status"):
                self.env.ask([], "{ x }")
        self.mode("ok")
        self.assertEqual(self.env.ask([], "{ x }"), {"data": {}})
        self.assert_collected(3)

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


    def command(self, mode, *args, **kwargs):
        """(exit, stdout, stderr) of the module's cli() and what it reported."""
        self.mode(mode)
        results = []
        text = self.reported(lambda: results.append(self.module.cli(self.binary, *args, **kwargs)))
        return results[0], text

    def test_a_setter_that_echoes_the_root_or_a_marker_is_withheld(self):
        root = self.module.RUN / "store marker 99"
        setter = ("config", "set", "run_store", "gamma", "--profile-dir", root, "--profile", "dev")
        withheld = self.module.WITHHELD
        for mode, private in (("echoroot", str(root)), ("echomarker", "ambient-marker")):
            with self.subTest(mode=mode, site="lifecycle"):
                self.mode(mode)
                results = []
                text = self.reported(lambda: results.append(self.module.set_gamma(self.binary, root, "3")))
                self.assertEqual(results[0][1:], (withheld, withheld))
                self.assertIn("a setter echoed a private marker", text)
                self.assertNotIn(private, text)
            with self.subTest(mode=mode):
                (_, out, err), text = self.command(mode, *setter)
                self.assertEqual((out, err), (withheld, withheld))
                self.assertIn("a setter echoed a private marker", text)
                self.assertNotIn(private, text)
                # An offline command may name its root; its output is unchanged.
                if mode == "echoroot":
                    result, text = self.command(mode, "config", "show", "--profile-dir", root)
                    self.assertEqual(result, (0, str(root), ""))
                    self.assertEqual(self.module.FAILURES, [])

    def test_the_setter_of_a_race_and_of_its_retry_is_not_repeated(self):
        echoed = "a setter echoed a private marker"
        for mode in ("echoroot", "echomarker"):
            with self.subTest(mode=mode):
                store = self.store()
                private = str(store.root) if mode == "echoroot" else "ambient-marker"
                self.mode(mode)
                with mock.patch.object(self.module, "Store", return_value=store):
                    text = self.reported(lambda: self.module.host_and_cli(self.binary, 0))
                    self.assertIn("writer against set 0: ", text)
                    self.assertEqual(self.module.FAILURES.count(echoed), 1)
                    self.assertNotIn(private, text)
                    # The winner is forced, so that the retry of the setter runs.
                    with mock.patch.object(self.module.appearance_race, "host_and_cli", return_value="graphql"):
                        text = self.reported(lambda: self.module.host_and_cli(self.binary, 1))
                self.assertEqual(self.module.FAILURES.count(echoed), 2, text)
                self.assertNotIn(private, text)
                if mode == "echomarker":
                    self.assertIn("set retry: exit 1", text)

    def test_old_current_uppercase_and_embedded_tokens_are_found(self):
        self.mode("ok")
        store = self.store()
        old, current = store.serve("read"), store.serve("read")
        old.close()
        current.close()
        for token in (old.token, current.token):
            for said in (token, token.upper(), "0f" + token + "a9", "x" * 9 + token + "\n"):
                with self.subTest(said=said[:8]):
                    (_, out, _), text = self.command("say:" + said, "config", "show")
                    self.assertEqual(out, self.module.WITHHELD)
                    self.assertNotIn(token, text.lower())
        short = "0123456789abcdef" * 3
        (_, out, _), _ = self.command("say:" + short, "config", "show", bearers=(short,))
        self.assertEqual(out, self.module.WITHHELD)
        clean = "updated run_store; revision 4\n" + short + "\n"
        result, _ = self.command("say:" + clean, "config", "set")
        self.assertEqual((result, self.module.FAILURES), ((0, clean, ""), []))
        (_, _, err), _ = self.command("ok", "config", "show")
        self.assertEqual(err, self.module.WITHHELD)

    def test_lookups_do_not_grow_with_the_number_of_hosts(self):
        def hosts(count):
            return [types.SimpleNamespace(token=hashlib.sha256(b"%d" % n).hexdigest()) for n in range(count)]

        text = "revision 4 " + "0123456789abcdef" * 20 + " done"
        for count in (50, 100):
            index = self.module.TokenIndex(hosts(count))
            self.assertFalse(index.found(text))
            # One window for every start in the run of 320 digits.
            self.assertEqual(index.lookups, 320 - 63)
        listed = hosts(2)
        index = self.module.TokenIndex(listed)
        later = hashlib.sha256(b"later").hexdigest()
        self.assertFalse(index.found(later))
        listed.append(types.SimpleNamespace(token=later))
        self.assertTrue(index.found(later))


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


class Bearers(Adapter):
    """D126: a bearer that a request carries, besides the launch bearer, is not
    repeated by the reply or by the output of the host."""

    def test_every_adapter_withholds_a_request_bearer_and_accepts_a_clean_refusal(self):
        runtime = load("runtime_bearers", "graphql_runtime/check.py")
        work = load("work_bearers", "graphql_work/check.py")
        control = load("control_bearers", "graphql_control/check.py", [sys.executable])
        configuration = load("config_bearers", "graphql_configuration/check.py", [sys.executable])
        adapters = (
            (runtime, lambda: runtime.Host(self.binary, self.folder, 1, runtime.token())),
            (work, lambda: work.Host(self.binary, self.folder, "topic:a", work.token())),
            (control, lambda: control.Host(self.binary, [])),
            (configuration, lambda: configuration.Host(self.binary, [], self.folder / "root")),
        )
        other = hashlib.sha256(b"another bearer").hexdigest()
        for module, launch in adapters:
            for mode in ("bearer401", "bearer401err", "clean401"):
                with self.subTest(module=module.__name__, mode=mode):
                    self.mode(mode)
                    module.FAILURES.clear()
                    printed = io.StringIO()
                    with contextlib.redirect_stdout(printed), contextlib.redirect_stderr(printed):
                        host = launch()
                        reply = host.post("{}", token=other)
                        host.finish()
                    said = printed.getvalue() + repr(module.FAILURES) + repr(getattr(module, "LEAKS", []))
                    self.assertNotIn(other, said)
                    if mode == "clean401":
                        self.assertTrue(reply.startswith(b"HTTP/1.1 401 "), reply)
                        self.assertEqual((host.failed, module.FAILURES), (None, []))
                    else:
                        self.assertEqual(reply, b"")
                        self.assertTrue(host.echoed and module.FAILURES)

        self.mode("bearer401")
        runtime.FAILURES.clear()
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            reply = runtime.serve_once(self.binary, self.folder, 1, lambda host: host.post("{}", token=other))[0]
        self.assertEqual(reply, b"")
        self.assertTrue(runtime.FAILURES)
        self.assertNotIn(other, printed.getvalue() + repr(runtime.FAILURES) + repr(runtime.LEAKS))

    def test_every_nonempty_bearer_of_a_request_head_is_taken(self):
        head = b"POST / HTTP/1.1\r\nAuthorization: Bearer aa\r\nauthorization: bearer bb \r\nHost: h"
        self.assertEqual(one_shot.bearers(head + b"\r\n\r\nAuthorization: Bearer cc"), {b"aa", b"bb"})
        self.assertEqual(one_shot.bearers(b"GET / HTTP/1.1\r\nAuthorization: Bearer \r\n\r\n"), set())


# `noko mesh serve`: its mode says what it announces.
LISTENER = r"""
import os, sys, time
mode = open(os.path.abspath(sys.argv[0]) + ".mode").read()
def say(text):
    sys.stdout.write(text)
    sys.stdout.flush()
if mode == "partial":
    say("listening 127.0.0.1:12"); time.sleep(120)
if mode == "eof":
    say("listening 127"); sys.exit(1)
if mode == "badport":
    say("listening 127.0.0.1:70000\n"); time.sleep(120)
if mode == "malformed":
    say("listening example.invalid:12\n"); time.sleep(120)
say("listening %s\n" % ("[::1]:12" if mode == "v6" else "127.0.0.1:12"))
if mode == "chatty":
    sys.stderr.write("e" * (1 << 20))
"""

# A commit that holds a lock until it gets one byte.
HOLDER = r"""
import fcntl, os, sys, time
mode = open(os.path.abspath(sys.argv[0]) + ".mode").read()
lock = open(os.path.join(os.path.dirname(os.path.abspath(sys.argv[0])), "lock"), "a")
fcntl.flock(lock, fcntl.LOCK_EX)
def say(text):
    sys.stderr.write(text)
    sys.stderr.flush()
if mode == "partial":
    say("hold"); time.sleep(120)
if mode == "eof":
    say("hold"); sys.exit(1)
say("holding\n")
if sys.stdin.buffer.read(1) != b"x":
    sys.exit(2)
if mode == "chatty":
    say("e" * (1 << 20))
sys.stdout.write("released")
"""


class Entries(Adapter):
    """D119 and D122: the harnesses that launch their own children. A held
    prefix, an early end and a bad address fail for their own cause; a child
    under stderr pressure does not block; every child ends collected."""

    def broken(self, module, name, failure, launch):
        """launch() must fail for the cause of each broken announcement."""
        for mode in BROKEN:
            with self.subTest(mode=mode), self.expire_partial(mode), \
                    mock.patch.object(module, name, self.mode(mode)), self.spawned(1), \
                    contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(failure, CAUSES[mode]):
                launch()

    def answer(self):
        module = load("answer_check", "graphql_answer_task/check.py")
        world = types.SimpleNamespace(binary=self.binary, base=self.folder, scope=lambda _topic: [])
        return module, world

    def test_the_answer_server(self):
        module, world = self.answer()
        self.broken(module, "ANNOUNCE_SECONDS", SystemExit, lambda: module.Serve(world, []))
        self.mode("ok")
        with self.spawned(1), module.Serve(world, []) as server:
            self.assertEqual(server.post("{ x }"), (200, {"data": {}}))
            self.assertEqual(server.close().code, 0)

    def test_a_failed_second_answer_channel_or_connection_collects_both(self):
        module, world = self.answer()
        self.mode("ok")
        failing = mock.Mock(side_effect=OSError("synthetic launch failure"))
        with self.spawned(1), module.Serve(world, []) as server, self.assertRaises(OSError):
            module.contend(server, failing, "{ x }", None)
        self.mode("refused")
        sleeper = [sys.executable, "-c", "import time; time.sleep(120)"]
        with mock.patch.object(module, "EXIT_SECONDS", 5.0), self.spawned(2), module.Serve(world, []) as server:
            status, body, host, command = module.contend(
                server, lambda: subprocess.Popen(sleeper, stdout=subprocess.PIPE, stderr=subprocess.PIPE),
                "{ x }", None)
            self.assertEqual((status, body), (0, {}))
            self.assertTrue(host.timed_out and command.timed_out)
            unused = types.SimpleNamespace(store="store", run=mock.Mock(side_effect=AssertionError("status read")))
            self.assertIsNone(module.race_verdict(status, body, host, command, unused, 1, "t-a"))

    def test_only_one_win_and_one_documented_refusal_pass_the_answer_race(self):
        module, _ = self.answer()

        def ended(code=0, out=b"", err=b"", timed_out=False):
            return owned.Ended(out, err, code, timed_out, [])

        def printed(value):
            return ended(out=json.dumps(value).encode() + b"\n")

        def payload(value):
            return {"data": {"answerTask": value}}

        def world(out=STATUS_VIEW, code=0, **how):
            """A store whose status read prints out, or raises as how says."""
            how = how or {"return_value": subprocess.CompletedProcess([], code, out, "")}
            return types.SimpleNamespace(store="race-store", run=mock.Mock(**how))

        def verdict(status, body, served, command, w=None):
            return module.race_verdict(status, body, served, command, w or world(), 1, "t-a")

        won = payload(dict(module.SUCCESS, taskId="t-a"))
        refusal = {"code": "conflict", "message": "handover state conflicts with the request"}
        lost_value = {"taskId": None, "taskState": None, "decisionKind": None, "requestId": None, "errors": [refusal]}
        lost = payload(lost_value)
        host = ended()
        cli_won = printed(CLI_VIEW)
        for reason in (b"stale_question", b"busy_acquire"):
            cli_lost = ended(1, err=b"noko: workflow continue: " + reason + b"\n")
            unread = world()
            self.assertIs(verdict(200, won, host, cli_lost, unread), True)
            unread.run.assert_not_called()
        read = world()
        self.assertIs(verdict(200, lost, host, cli_won, read), False)
        read.run.assert_called_once_with("workflow", "status", "--store", "race-store", "--run-id", 1)

        # The expected views have the printed shapes, so equal malformed ones
        # would not pass unseen.
        self.assertTrue(rendered_view(json.loads(STATUS_VIEW)))
        self.assertTrue(rendered_view(CLI_VIEW))
        for malformed in (dict(CLI_VIEW, digest="cc"), dict(CLI_VIEW, terminal={"cause": "succeeded"}),
                          dict(CLI_VIEW, receipts=[dict(CLI_VIEW["receipts"][0], key={"ticket": "1"})])):
            self.assertFalse(rendered_view(malformed), malformed)

        # One change to the winning output at a time.
        first, second = CLI_VIEW["receipts"]
        cut = {name: value for name, value in CLI_VIEW["terminal"].items() if name != "sink"}
        for name, value in (
                ("terminal only", {"terminal": CLI_VIEW["terminal"]}),
                ("another run", dict(CLI_VIEW, id="2")),
                ("changed revision", dict(CLI_VIEW, revision="8")),
                ("changed digest", dict(CLI_VIEW, digest="c3" * 31 + "c4")),
                ("missing receipt", dict(CLI_VIEW, receipts=[first])),
                ("changed receipt key", dict(CLI_VIEW, receipts=[first, dict(second, key=["2", "2", "0", "1", "2"])])),
                ("changed receipt revision", dict(CLI_VIEW, receipts=[first, dict(second, revision="5")])),
                ("truncated terminal", dict(CLI_VIEW, terminal=cut)),
                ("an added member", dict(CLI_VIEW, extra=None))):
            with self.subTest(printed=name):
                self.assertIsNone(verdict(200, lost, host, printed(value)))
        # One change to the losing document at a time.
        for name, body in (
                ("no message", payload(dict(lost_value, errors=[{"code": "conflict"}]))),
                ("another message", payload(dict(lost_value, errors=[dict(refusal, message="m")]))),
                ("a second error", payload(dict(lost_value, errors=[refusal, refusal]))),
                ("a task id", payload(dict(lost_value, taskId="t-a"))),
                ("an added root member", dict(lost, errors=[]))):
            with self.subTest(document=name):
                self.assertIsNone(verdict(200, body, host, cli_won))
        # A status read that failed, is malformed or is not of a succeeded run 1.
        for name, w in (
                ("failed", world(code=1)),
                ("not JSON", world(out="{")),
                ("not an object", world(out="[]")),
                ("pending", world(out=json.dumps(dict(json.loads(STATUS_VIEW), terminal=None)))),
                ("another run", world(out=STATUS_VIEW.replace('"id":"1"', '"id":"2"'))),
                ("timed out", world(side_effect=subprocess.TimeoutExpired("status", 60)))):
            with self.subTest(status=name):
                self.assertIsNone(verdict(200, lost, host, cli_won, w))
        # A view that both print but that is not of this run does not count.
        other = world(out=STATUS_VIEW.replace('"id":"1"', '"id":"2"'))
        self.assertIsNone(verdict(200, lost, host, printed(dict(CLI_VIEW, id="2")), other))

        cli_lost = ended(1, err=b"noko: workflow continue: stale_question\n")
        malformed = payload({"errors": []})
        for status, body, served, command in (
                (200, {}, host, cli_lost), (200, {}, host, cli_won), (200, {"data": None}, host, cli_won),
                (200, malformed, host, cli_lost), (200, malformed, host, cli_won), (500, won, host, cli_lost),
                (200, won, host, ended(1, err=b"noko: workflow continue: corrupt\n")),
                (200, won, host, ended(1)), (200, won, host, cli_won), (200, lost, host, cli_lost),
                (200, won, host, ended(-9, err=cli_lost.err, timed_out=True)),
                (200, won, host, ended(-11, err=cli_lost.err)), (200, lost, host, ended(out=b"{}")),
                (200, won, ended(1), cli_lost), (200, won, ended(-9, timed_out=True), cli_lost),
                (200, lost, ended(err=b"noise"), cli_won)):
            with self.subTest(body=body, served=served, command=command):
                self.assertIsNone(verdict(status, body, served, command))

    def attempts(self):
        module = load("attempts_process", "task_attempts/process.py")
        suite = module.Suite(self.binary, Path(tempfile.mkdtemp(dir=SCRATCH)) / "suite")
        self.addCleanup(suite.close)
        return module, suite, {"grant": {"revision": "1", "expected": "1"}}

    def test_the_attempt_hosts(self):
        module, suite, binding = self.attempts()
        self.broken(module, "ANNOUNCE_SECONDS", SystemExit, lambda: suite.serve("takeoverTask", binding))
        self.mode("ok")
        with self.spawned(1):
            process, bearer, url = suite.serve("takeoverTask", binding)
            self.assertEqual(suite.post(url, bearer, "{ x }", {}), (200, b'{"data":{}}'))
            suite.finish_host(process)

    def test_a_stalled_second_attempt_host_and_a_failed_post_leave_nothing(self):
        module, suite, binding = self.attempts()
        before = open_descriptors()
        with self.spawned(2), suite:
            self.mode("ok")
            _, bearer, url = suite.serve("reportAttempt", binding)
            with mock.patch.object(module, "ANNOUNCE_SECONDS", self.mode("partial")), \
                    self.assertRaisesRegex(SystemExit, "no line in"):
                suite.serve("reportAttempt", binding)
            with mock.patch.object(module, "EXIT_SECONDS", 5.0), \
                    mock.patch.object(one_shot, "exchange", return_value=(b"", "synthetic exchange failure")), \
                    self.assertRaisesRegex(SystemExit, "synthetic exchange failure"):
                suite.post(url, bearer, "{ x }", {})
        self.assertEqual(open_descriptors(), before)

    def handover(self):
        module = load("handover_check", "task_handover_packets/check.py")
        self.addCleanup(module.release)
        world = types.SimpleNamespace(binary=self.binary, base=self.folder, store=self.folder, scope=lambda: [])
        claim = types.SimpleNamespace(w=world, task="t-a")
        return module, world, claim, {"grant": {"operation": "takeoverTask", "revision": "1", "expected": "1"}}

    def test_the_handover_servers(self):
        module, world, claim, binding = self.handover()

        def announced():
            with module.World.server(world, []):
                self.fail("a broken server was used")

        self.broken(module, "ANNOUNCE_SECONDS", SystemExit, announced)
        self.broken(module, "ANNOUNCE_SECONDS", SystemExit, lambda: module.Claim.serve(claim, binding))
        self.mode("ok")
        with self.spawned(1), module.World.server(world, []) as post:
            self.assertEqual(post("{ x }"), (200, {"data": {}}))
        with self.spawned(1):
            code, data, err = module.Claim.post(claim, module.Claim.serve(claim, binding), "{ x }", {})
            self.assertEqual((code, data, len(err)), (0, {}, 1 << 20))

    def test_a_reply_counts_only_if_its_host_then_ends_cleanly(self):
        module, world, _, _ = self.handover()
        settle = owned.settle
        # linger answers and closes as ok does, then stays alive.
        for mode, seconds, change, cause in (
                ("ok", 60.0, {}, None),
                ("linger", 5.0, {}, "did not exit in 5.0 seconds"),
                ("ok", 60.0, {"errors": ["synthetic cleanup failure"]}, "synthetic cleanup failure"),
                ("ok", 60.0, {"code": None}, "did not end cleanly: exit None")):
            self.mode(mode)
            collect = mock.patch.object(owned, "settle",
                                        side_effect=lambda *args: settle(*args)._replace(**change))
            with self.subTest(mode=mode, change=change), mock.patch.object(module, "EXIT_SECONDS", seconds), \
                    self.spawned(1), collect as collected:
                with module.World.server(world, []) as post:
                    if cause is None:
                        self.assertEqual(post("{ x }"), (200, {"data": {}}))
                    else:
                        with self.assertRaisesRegex(owned.RaceFailed, cause):
                            post("{ x }")
                self.assertEqual(collected.call_count, 1)

    def test_a_failed_competitor_or_exchange_leaves_no_handover_server(self):
        module, world, claim, binding = self.handover()
        self.mode("ok")
        # The competing command fails while a server is held.
        with self.spawned(1):
            module.Claim.serve(claim, binding)
            module.release()
        interrupted = mock.patch.object(module.http.client.HTTPConnection, "getresponse",
                                        side_effect=RuntimeError("synthetic interruption"))
        with interrupted, self.spawned(1), self.assertRaisesRegex(owned.RaceFailed, "synthetic interruption"):
            with module.World.server(world, []) as post:
                post("{ x }")
        with interrupted, self.spawned(1), self.assertRaisesRegex(owned.RaceFailed, "synthetic interruption"):
            module.Claim.post(claim, module.Claim.serve(claim, binding), "{ x }", {})

    def test_the_instance_console(self):
        with mock.patch.dict(os.environ, {"TMPDIR": str(SCRATCH)}):
            module = load("instance_check", "instance_console/check.py")
        world = module.World(self.binary, f"entry-{self.folder.name}")
        for mode in (*BROKEN, "refused"):
            cause = CAUSES.get(mode, "no connection")
            with self.subTest(mode=mode), self.expire_partial(mode), \
                    mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)):
                self.launched = len(one_shot.HOSTS)
                with self.assertRaisesRegex(SystemExit, cause):
                    world.post("read", "{ x }")
                self.assert_collected(1)
        self.mode("ok")
        self.launched = len(one_shot.HOSTS)
        self.assertEqual(world.post("read", "{ x }"), {"data": {}})
        self.assertEqual(world.status, 200)
        self.assert_collected(1)

    def test_the_mesh_server(self):
        module = load("mesh_cli", "mesh_drone_ops/cli_check.py")
        (self.folder / "cwd").mkdir()
        listener = script(self.folder, LISTENER, "listener")
        module.NOKO, module.SCRATCH, module.ENV = str(listener), self.folder, {"PATH": "/usr/bin:/bin"}

        def mode(name):
            Path(f"{listener}.mode").write_text(name)
            return 5.0 if name == "partial" else 60.0

        for name, cause in (("partial", "no line in"), ("eof", "end of output before a line"),
                            ("badport", "bad readiness line"), ("malformed", "bad readiness line")):
            with self.subTest(mode=name), mock.patch.object(module, "READY_SECONDS", mode(name)), self.spawned(1), \
                    self.assertRaisesRegex((owned.NotReady, AssertionError), cause):
                with module.Server(self.folder):
                    self.fail("a broken server was used")
        for name, host in (("ok", "127.0.0.1"), ("v6", "::1")):
            mode(name)
            with self.subTest(mode=name), self.spawned(1), module.Server(self.folder) as server:
                self.assertEqual((server.host, server.port), (host, 12))
                server.stopped()
        mode("chatty")
        with self.spawned(1), self.assertRaisesRegex(AssertionError, "eeee"):
            with module.Server(self.folder) as server:
                server.stopped()

    def test_a_held_commit(self):
        module = load("topic_check", "topicdelegation/check.py", ["noko", "forge", "cuts"])
        holder = script(self.folder, HOLDER, "holder")

        def mode(name):
            Path(f"{holder}.mode").write_text(name)
            return 5.0 if name == "partial" else 60.0

        def lock_free():
            with open(self.folder / "lock", "a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return False
                return True

        def busy():
            self.assertFalse(lock_free(), "the lock is not held during the competing edit")

        for name, cause in (("partial", "no line in"), ("eof", "end of output before a line")):
            with self.subTest(mode=name), mock.patch.object(module, "HOLD_SECONDS", mode(name)), self.spawned(1), \
                    self.assertRaisesRegex(owned.NotReady, cause):
                module.held_commit([str(holder)], busy)
            self.assertTrue(lock_free())
        mode("ok")
        with self.spawned(1), self.assertRaisesRegex(OSError, "synthetic edit failure"):
            module.held_commit([str(holder)], mock.Mock(side_effect=OSError("synthetic edit failure")))
        self.assertTrue(lock_free())
        for name, noise in (("ok", 0), ("chatty", 1 << 20)):
            mode(name)
            with self.subTest(mode=name), self.spawned(1):
                ended = module.held_commit([str(holder)], busy)
                self.assertEqual((ended.code, ended.out, len(ended.err)), (0, b"released", noise))
            self.assertTrue(lock_free())


# A command behind a gate. It starts a fixture of its HOME, if it has one, and
# says that it is there only once the fixture holds its lock. mode "deaf" does
# not end after the gate was opened.
GATED = r"""
import os, subprocess, sys, time
mode = open(os.path.abspath(sys.argv[0]) + ".mode").read()
reached, release, home, prelude = sys.argv[1:5]
fixture = None
if home:
    body = open(prelude).read() + "print('held', flush=True)\ntime.sleep(90)\n"
    fixture = subprocess.Popen([sys.executable, "-c", body], env={"HOME": home}, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL)
    fixture.stdout.readline()
with open(reached, "w") as marker:
    marker.write("1")
end = time.monotonic() + 60
while not os.path.exists(release) and time.monotonic() < end:
    time.sleep(0.02)
if mode == "deaf":
    time.sleep(120)
if fixture:
    fixture.kill()
    fixture.wait()
sys.stdout.write('"conflict"')
"""


class Services(Adapter):
    """D118, D121, D134 to D136 and D139 to D141: ownership of gated commands
    and of one-shot hosts, one collection per child and the verdicts of replies
    whose host must have ended cleanly."""

    def packets(self):
        module = load("packet_services", "task_handover_packets/check.py")
        self.addCleanup(module.release)
        return module

    def folder_named(self, name):
        path = self.folder / name
        path.mkdir()
        return path

    def test_a_gated_command_and_its_fixture_never_survive(self):
        module = self.packets()
        gated = script(self.folder, GATED, "gated")
        prelude = self.folder / "prelude.py"
        prelude.write_text(owned.FIXTURE_PRELUDE)

        def refuse(_path):
            raise OSError("synthetic release failure")

        for site in ("worker", "barrier"):
            for mode, broken, cause in (("ok", None, None), ("ok", refuse, "synthetic release failure"),
                                        ("deaf", None, "did not end in 5.0 seconds")):
                with self.subTest(site=site, mode=mode, cause=cause):
                    Path(f"{gated}.mode").write_text(mode)
                    home = self.folder_named(f"{site}-{mode}-{broken is not None}")
                    worker = site == "worker"
                    reached = home / ("launch-G" if worker else "reached")
                    release = home / ("release-G" if worker else "release")
                    owner = subprocess.Popen(
                        [str(gated), str(reached), str(release), str(home) if worker else "", str(prelude)],
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    self.addCleanup(owned.reap, [owner], 0.0)
                    probed = []

                    def run():
                        if worker:
                            module.behind_gate(owner, home, lambda: probed.append(1))
                        else:
                            module.behind_barrier(owner, home, "control", lambda: probed.append(1))

                    with mock.patch.object(module, "open_gate", broken or module.open_gate), \
                            mock.patch.object(module, "GATE_SECONDS", 5.0 if mode == "deaf" else 45.0):
                        if cause is None:
                            run()
                            left = owned.collected(owner)
                            self.assertEqual((left.code, left.out), (0, b'"conflict"'))
                        else:
                            with self.assertRaisesRegex(owned.RaceFailed, cause):
                                run()
                    self.assertEqual(probed, [1])
                    self.assertIsNotNone(owned.collected(owner))
                    self.assertTrue(owner.stdout.closed and owner.stderr.closed)
                    if worker:
                        owned.wait_unlocked(home, 0.0)

    def test_every_attempt_and_handover_child_is_collected_once_and_retired(self):
        attempts = load("attempts_once", "task_attempts/process.py")
        suite = attempts.Suite(self.binary, self.folder_named("base") / "suite")
        self.addCleanup(suite.close)
        binding = {"grant": {"revision": "1", "expected": "1"}}

        every = []

        def once(children):
            every.extend(children)
            self.assert_completed_once(children)
            self.assertEqual((suite.children, suite.hosts), ([], {}))

        self.mode("ok")
        # Three hosts hold one grant at the same time.
        with self.spawned(3) as children:
            hosts = [suite.serve("reportAttempt", binding) for _ in range(3)]
            self.assertEqual(len(suite.children), 3)
            for process, bearer, url in hosts:
                self.assertEqual(suite.post(url, bearer, "{ x }", {}), (200, b'{"data":{}}'))
                suite.finish_host(process)
            once(children)
        with mock.patch.object(attempts, "ANNOUNCE_SECONDS", self.mode("partial")), self.spawned(1) as children:
            with self.assertRaisesRegex(SystemExit, "no line in"):
                suite.serve("reportAttempt", binding)
            once(children)
        self.mode("ok")
        with self.spawned(1) as children:
            _, bearer, url = suite.serve("reportAttempt", binding)
            with mock.patch.object(one_shot, "exchange", side_effect=RuntimeError("synthetic talk failure")), \
                    self.assertRaisesRegex(owned.RaceFailed, "synthetic talk failure"):
                suite.post(url, bearer, "{ x }", {})
            once(children)
        with self.spawned(1) as children:
            client = subprocess.Popen([sys.executable, "-c", "pass"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE)
            suite.children.append(client)
            self.assertEqual(suite.communicate(client, b""), (b"", b""))
            suite.close()
            once(children)

        module, world, claim, grant = self.packet_claim()
        self.mode("ok")
        with self.spawned(1) as children:
            module.Claim.post(claim, module.Claim.serve(claim, grant), "{ x }", {})
            # Before the fallback.
            self.assertEqual(module.HELD, [])
            module.release()
        every.extend(children)
        self.assertEqual(([child.collections for child in children], module.HELD), ([1], []))
        with mock.patch.object(module, "ANNOUNCE_SECONDS", self.mode("partial")), self.spawned(1) as children:
            with self.assertRaisesRegex(SystemExit, "no line in"):
                module.Claim.serve(claim, grant)
        every.extend(children)
        self.assertEqual(([child.collections for child in children], module.HELD), ([1], []))

        answer = load("answer_once", "graphql_answer_task/check.py")
        self.mode("ok")
        failing = mock.Mock(side_effect=OSError("synthetic launch failure"))
        with self.spawned(1) as children:
            with answer.Serve(world, []) as server, self.assertRaises(OSError):
                answer.contend(server, failing, "{ x }", None)
        every.extend(children)
        self.assert_completed_once(children)
        # Teardown collects nothing a second time.
        suite.close()
        module.release()
        self.assert_completed_once(every)

    def test_a_timeout_retry_is_one_collection_and_two_successes_are_two(self):
        popen = subprocess.Popen
        calls = []

        def stalled_once(_child, *_args, **_kwargs):
            calls.append(1)
            if len(calls) == 1:
                raise subprocess.TimeoutExpired("synthetic", 0.0)
            return b"known out", b"known err"

        with self.spawned(1) as children, mock.patch.object(popen, "communicate", stalled_once):
            child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.addCleanup(owned.reap, [child], 0.0)
            first = owned.settle(child, 5.0)
            self.assertEqual(first, (b"known out", b"known err", -signal.SIGKILL, True, []))
            self.assertIs(owned.settle(child, 5.0), first)
            [again] = owned.reap([child], grace=0.0)
            self.assertIs(again, first)
        self.assertEqual((child.attempts, child.collections, len(calls)), (2, 1, 2))
        self.assert_completed_once(children)

        # The same verdict refuses a child that is drained twice.
        with self.spawned(1) as children:
            child = subprocess.Popen([sys.executable, "-c", "pass"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.addCleanup(owned.reap, [child], 0.0)
            child.communicate(timeout=60)
            child.communicate(timeout=60)
        with self.assertRaises(AssertionError):
            self.assert_completed_once(children)

    def test_a_url_handed_to_another_client_leaves_both_registries(self):
        attempts = load("attempts_handoff", "task_attempts/process.py")
        suite = attempts.Suite(self.binary, self.folder_named("base") / "suite")
        self.addCleanup(suite.close)
        binding = {"grant": {"revision": "1", "expected": "1"}}

        self.mode("ok")
        with self.spawned(3) as children:
            peer, bearer, url = suite.serve("takeoverTask", binding)
            token, _ = suite.claim_cli(binding)
            # Before close(): only the peer that was not used is still held.
            self.assertEqual((suite.children, suite.hosts), ([peer], {url: peer}))
            _, used, client = children
            self.assert_completed_once([used, client])
            for child in (used, client):
                self.assertTrue(child.stdout.closed and child.stderr.closed)
            self.assertEqual(token, "t" * 43)
            self.assertEqual(suite.post(url, bearer, "{ x }", {}), (200, b'{"data":{}}'))
            suite.finish_host(peer)
            self.assertEqual((suite.children, suite.hosts), ([], {}))
        self.assert_completed_once(children)

        with self.spawned(1) as children, mock.patch.object(suite, "image", return_value=b"board"):
            attempts.disconnected(suite, binding, b"board")
            self.assertEqual((suite.children, suite.hosts), ([], {}))
        self.assertEqual(Path(f"{self.binary}.got").read_bytes(), b"POST /graphql HTTP/1.1\r\n")
        suite.close()
        self.assert_completed_once(children)

    def test_a_completed_takeover_client_is_not_drained_again(self):
        module, world, claim, binding = self.packet_claim()

        def take():
            return module.Claim.take_with_client(claim, module.Claim.serve(claim, binding))

        def undrained(children, collections):
            host, client = children
            # Before any release: the host left HELD and no child is drained twice.
            self.assertEqual(module.HELD, [])
            self.assertEqual([child.collections for child in (host, client)], collections)
            self.assertEqual(client.attempts, collections[1])
            for child in (host, client):
                self.assertTrue(child.stdout.closed and child.stderr.closed)

        self.mode("ok")
        with self.spawned(2) as children:
            code, _, _, token, host = take()
            self.assertEqual((code, token, host), (0, "t" * 43, 0))
            undrained(children, [1, 1])
            self.assertEqual([child.returncode for child in children], [0, 0])
            self.assertEqual([child.attempts for child in children], [1, 1])

        with self.spawned(2) as children, mock.patch.object(module, "EXIT_SECONDS", 5.0):
            self.mode("linger")
            with self.assertRaisesRegex(owned.RaceFailed, "did not exit in 5.0 seconds"):
                take()
            undrained(children, [1, 1])
            # The host was killed after its drain timed out and was drained
            # again; the client had completed and exited 0.
            self.assertEqual([child.returncode for child in children], [-signal.SIGKILL, 0])
            self.assertEqual([child.attempts for child in children], [2, 1])
            module.release()
        self.assert_completed_once(children)

        self.mode("ok")
        fdopen = os.fdopen

        class Undecodable:
            """The pipe of FD 3, read to its end and then handed over as bytes
            that are no text."""

            def __init__(pipe, descriptor, mode):
                pipe.stream = fdopen(descriptor, mode)

            def __enter__(pipe):
                return pipe

            def __exit__(pipe, *_):
                pipe.stream.close()

            def read(pipe):
                pipe.stream.read()
                return b"\xff"

        # Only the pipe of FD 3: Popen opens its own pipes through io.open.
        with self.spawned(2) as children, mock.patch.object(module.os, "fdopen", Undecodable):
            with self.assertRaisesRegex(UnicodeDecodeError, "invalid start byte"):
                take()
            undrained(children, [1, 1])
        module.release()
        self.assert_completed_once(children)

        before = open_descriptors()
        with self.spawned(1) as children:
            served = module.Claim.serve(claim, binding)
            with mock.patch.object(module, "fd3", side_effect=OSError("synthetic launch failure")), \
                    self.assertRaisesRegex(OSError, "synthetic launch failure"):
                module.Claim.take_with_client(claim, served)
            self.assertEqual(module.HELD, [])
            self.assert_completed_once(children)
        self.assertEqual(open_descriptors(), before)
        module.release()
        self.assert_completed_once(children)

    def test_a_snapshot_host_that_echoes_its_bearer_fails_without_a_post(self):
        module = load("snapshot_echo", "graphql_session_snapshot/check.py")
        store = self.folder_named("store")
        for mode, status in (("idle124", 124), ("disconnect", 0)):
            for echo in (False, True):
                with self.subTest(mode=mode, echo=echo):
                    self.mode(mode + (" echo" if echo else ""))
                    self.launched = len(one_shot.HOSTS)
                    module.FAILURES.clear()
                    module.CHANNELS.clear()
                    out = io.StringIO()
                    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                        host = module.Host(self.binary, store, 7)
                        self.assertIsNotNone(host.port, host.failure)
                        if mode == "disconnect":
                            module.socket.create_connection(("127.0.0.1", host.port), timeout=30).close()
                        self.assertEqual(host.finish(30), status)
                    self.assertEqual(module.FAILURES, [one_shot.ECHOED] if echo else [])
                    self.assertTrue(host.closed())
                    self.assert_collected(1)
                    self.assertEqual(host.proc.returncode, status)
                    for text in (out.getvalue(), repr(module.FAILURES), repr(module.CHANNELS)):
                        self.assertNotIn(host.token, text)

    def packet_claim(self):
        module = self.packets()
        world = types.SimpleNamespace(binary=self.binary, base=self.folder, store=self.folder,
                                      scope=lambda *_: [])
        claim = types.SimpleNamespace(w=world, task="t-a", handover="h")
        return module, world, claim, {"grant": {"operation": "takeoverTask", "revision": "1", "expected": "1"}}

    def test_a_failing_competitor_keeps_its_error_and_the_held_server_is_collected(self):
        module, _, claim, binding = self.packet_claim()
        self.mode("ok")
        interrupted = mock.patch.object(module.http.client.HTTPConnection, "getresponse",
                                        side_effect=RuntimeError("synthetic competitor failure"))
        servers = []

        def competing(_binary, _base):
            servers.append(module.Claim.serve(claim, binding))
            competitor = module.Claim.serve(claim, binding)
            with interrupted:
                module.Claim.post(claim, competitor, "{ x }", {})

        argv = ["check.py", str(self.binary), str(self.binary)]
        with mock.patch.object(module, "suite", competing), mock.patch.object(sys, "argv", argv), \
                mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": str(SCRATCH)}), self.spawned(2):
            with self.assertRaisesRegex(owned.RaceFailed, "synthetic competitor failure"):
                module.main()
            # Before any cleanup of this control.
            [(held, _)] = servers
            self.assertIsNotNone(owned.collected(held))
            self.assertEqual(module.HELD, [])

    def test_an_answer_reply_counts_only_after_a_clean_host(self):
        module = load("answer_clean", "graphql_answer_task/check.py")
        world = types.SimpleNamespace(binary=self.binary, base=self.folder, scope=lambda _topic: [])
        settle = owned.settle
        success = {"data": {"answerTask": dict(module.SUCCESS, taskId="t-a")}}
        Path(f"{self.binary}.reply").write_text(json.dumps(success))
        for mode, seconds, change in (("ok", 60.0, {}), ("linger", 5.0, {}), ("ok", 60.0, {"code": -9}),
                                      ("ok", 60.0, {"code": None}),
                                      ("ok", 60.0, {"errors": ["synthetic cleanup failure"]})):
            self.mode(mode)
            with self.subTest(mode=mode, change=change), mock.patch.object(module, "EXIT_SECONDS", seconds), \
                    self.spawned(1), mock.patch.object(owned, "settle",
                                                       side_effect=lambda *a: settle(*a)._replace(**change)):
                if mode == "ok" and not change:
                    self.assertEqual(module.serve(world, [], "{ x }"), (200, success))
                else:
                    with self.assertRaisesRegex(owned.RaceFailed, "did not end cleanly"):
                        module.serve(world, [], "{ x }")

    def test_a_claim_reply_counts_only_after_the_wanted_exit(self):
        module, _, claim, binding = self.packet_claim()
        cut = {"RH_CRASH_POINT": "task_before_reply"}
        settle = owned.settle
        conflict = {"data": {"takeoverTask": {
            "attemptId": None, "sessionId": None, "fence": None, "hostId": None, "expiresAt": None,
            "heartbeatToken": None, "heartbeatMs": None, "packet": None, "errors": [{"code": "conflict"}]}}}
        taking = {"query": module.TAKEOVER, "variables": {"input": {"taskId": claim.task}}}
        # A report under its own settle grant, after Claim.settle_grant and
        # Claim.report: synthetic lease, attempt, token, snapshot and digest.
        snapshot = {"schema": "local-terminal-1", "sessionId": "s-1", "parentSessionId": None, "workflowId": "w-1",
                    "status": "completed", "startedMs": 1, "endedMs": 2, "priorExecutionIds": ["s-0"],
                    "steps": [{"stepId": "each", "executionId": "e1", "status": "completed", "output": "implemented",
                               "outputDigest": hashlib.sha256(b"implemented").hexdigest()}]}
        settling = {"grant": {"operation": "reportAttempt", "revision": "1", "expected": "1"},
                    "lease": {"attemptId": "a-1", "sessionId": "s-1", "generation": 2, "fence": 2},
                    "report": {"mode": "settle",
                               "snapshotDigest": hashlib.sha256(module.canonical(snapshot)).hexdigest(),
                               "deliverables": []}}
        reporting = {"query": module.REPORT, "variables": {"input": {
            "attemptId": "a-1", "token": "t" * 43, "snapshot": snapshot, "deliverables": []}}}
        reported = {"data": {"reportAttempt": {"taskState": "done", "handoverId": claim.handover, "errors": []}}}
        got = Path(f"{self.binary}.got")
        # What each host was launched for and what it read, also when its post
        # failed.
        observed = []

        def post(bound, sent, env=None):
            """(operation of the host, the request it read, exit, data)."""
            got.unlink(missing_ok=True)
            served = module.Claim.serve(claim, bound, env=env)
            argv = served[0].args
            seen = {"operation": argv[argv.index("--operation") + 1], "raw": b""}
            observed.append(seen)
            try:
                code, data, _ = module.Claim.post(claim, served, sent["query"], sent["variables"])
            finally:
                # Only reads here: a parse error must not replace the failure.
                if got.exists():
                    seen["raw"] = got.read_bytes()
            return (*read_by(seen), code, data)

        def read_by(seen):
            body = seen["raw"].partition(b"\r\n\r\n")[2]
            return seen["operation"], json.loads(body) if body else None

        def sent_again(want):
            """The second host was launched for and read exactly want."""
            # A boolean, so that no lease token reaches the output.
            self.assertTrue(read_by(observed[-1]) == want, "the second host read another request")

        # Written out by hand, not taken from the harness or the values sent.
        taken_again = ("takeoverTask", {"query": (
            "mutation($input:TakeoverTaskInput!){takeoverTask(input:$input){attemptId sessionId fence hostId "
            "expiresAt heartbeatToken heartbeatMs packet{handoverId digest resumeStepId} errors{code}}}"),
            "variables": {"input": {"taskId": "t-a"}}})
        reported_again = ("reportAttempt", {"query": (
            "mutation($input:ReportAttemptInput!){reportAttempt(input:$input){taskState handoverId errors{code}}}"),
            "variables": {"input": {
                "attemptId": "a-1", "token": "ttttttttttttttttttttttttttttttttttttttttttt", "deliverables": [],
                "snapshot": {
                    "schema": "local-terminal-1", "sessionId": "s-1", "parentSessionId": None, "workflowId": "w-1",
                    "status": "completed", "startedMs": 1, "endedMs": 2, "priorExecutionIds": ["s-0"],
                    "steps": [{"stepId": "each", "executionId": "e1", "status": "completed", "output": "implemented",
                               "outputDigest": "6842ca7df10554ecae09529503fafc52abfb2b8dca1747a0811da4adc6290f52"}]}}}})

        def answer(payload):
            Path(f"{self.binary}.reply").write_text(json.dumps(payload))

        for name, bound, payload, sent, replayed in (("takeover conflict", binding, conflict, taking, False),
                                                     ("repeated report", settling, reported, reporting, True)):
            answer(payload)
            operation = bound["grant"]["operation"]
            want = (operation, sent, 0, payload["data"])
            # The requested cut is 42 and nothing else.
            for change, cause in (({"code": 42}, None), ({}, "wanted 42")):
                self.mode("ok")
                with self.subTest(payload=name, cut=change), self.spawned(1) as children, \
                        mock.patch.object(owned, "settle", side_effect=lambda *a: settle(*a)._replace(**change)):
                    if cause is None:
                        self.assertEqual(post(bound, sent, cut), (operation, sent, 42, payload["data"]))
                    else:
                        with self.assertRaisesRegex(owned.RaceFailed, cause):
                            post(bound, sent, cut)
                    self.assertEqual(module.HELD, [])
                self.assert_completed_once(children)
            # A replay is a second post of the same bytes to a fresh host, and
            # only that host is at fault.
            for mode, seconds, change, cause in (
                    ("ok", 60.0, {}, None),
                    ("linger", 5.0, {}, "did not exit in 5.0 seconds"),
                    ("ok", 60.0, {"code": -11}, "did not end cleanly"),
                    ("ok", 60.0, {"code": None}, "did not end cleanly: exit None"),
                    ("ok", 60.0, {"code": 42}, "wanted 0"),
                    ("ok", 60.0, {"errors": ["synthetic cleanup failure"]}, "synthetic cleanup failure")):
                self.mode("ok")
                with self.subTest(payload=name, mode=mode, change=change), \
                        self.spawned(2 if replayed else 1) as children:
                    if replayed:
                        self.assertEqual(post(bound, sent), want)
                    self.mode(mode)
                    with mock.patch.object(module, "EXIT_SECONDS", seconds), \
                            mock.patch.object(owned, "settle",
                                              side_effect=lambda *a: settle(*a)._replace(**change)):
                        if cause is None:
                            self.assertEqual(post(bound, sent), want)
                        else:
                            with self.assertRaisesRegex(owned.RaceFailed, cause):
                                post(bound, sent)
                    if replayed:
                        sent_again(reported_again)
                    else:
                        sent_again(taken_again)
                    self.assertEqual(module.HELD, [])
                self.assert_completed_once(children)

        # A second host with another operation or snapshot fails the comparison,
        # though its shutdown fails exactly as expected.
        other = json.loads(json.dumps(reporting))
        other["variables"]["input"]["snapshot"]["status"] = "failed"
        for name, bound, sent in (("another operation", binding, reporting), ("another snapshot", settling, other)):
            self.mode("ok")
            with self.subTest(second=name), self.spawned(2) as children:
                self.assertEqual(post(settling, reporting)[1], reported_again[1])
                with mock.patch.object(owned, "settle",
                                       side_effect=lambda *a: settle(*a)._replace(code=-11)), \
                        self.assertRaisesRegex(owned.RaceFailed, "did not end cleanly"):
                    post(bound, sent)
                with self.assertRaisesRegex(AssertionError, "read another request"):
                    sent_again(reported_again)
            self.assert_completed_once(children)

        # What is no replay of the report does not pass as one.
        self.mode("ok")
        want = ("reportAttempt", reporting, 0, reported["data"])
        answer(reported)
        first = post(settling, reporting)
        self.assertEqual([first, post(settling, reporting)], [want] * 2)
        self.assertNotEqual([first], [want] * 2)
        self.assertNotEqual([first, post(binding, reporting)], [want] * 2)
        for handover in (None, "another"):
            answer({"data": {"reportAttempt": dict(reported["data"]["reportAttempt"], handoverId=handover)}})
            self.assertNotEqual([first, post(settling, reporting)], [want] * 2, handover)
        self.assertEqual(module.HELD, [])

    def test_only_matching_payloads_and_exits_pass_the_request_race(self):
        module = self.packets()

        def won(identity="r-1"):
            return {"taskId": "t-r1", "taskState": "running", "decisionKind": None, "requestId": identity,
                    "errors": []}

        lost = {"taskId": None, "taskState": None, "decisionKind": None, "requestId": None,
                "errors": [{"code": "conflict", "message": "handover state conflicts with the request"}]}

        def reply(value, status=200):
            return status, {"data": {"requestTaskHandover": value}}

        def verdict(remote, command):
            return module.request_race("t-r1", remote, command)

        for remote, command in ((reply(won()), (1, lost)), (reply(lost), (0, won())), (reply(won()), (0, won()))):
            self.assertEqual(verdict(remote, command), "r-1", (remote, command))
        again = dict(lost, errors=lost["errors"] * 2)
        for name, remote, command in (
                ("signal after output", reply(lost), (-9, won())),
                ("success that exits 1", reply(lost), (1, won())),
                ("conflict that exits 0", reply(won()), (0, lost)),
                ("another task", reply(lost), (0, dict(won(), taskId="t-r2"))),
                ("another state", reply(dict(won(), taskState="waiting")), (1, lost)),
                ("an extra error", reply(won()), (1, again)),
                ("another error", reply(dict(lost, errors=[{"code": "internal", "message": "x"}])), (0, won())),
                ("an empty id", reply(won("")), (1, lost)),
                ("different ids", reply(won()), (0, won("r-2"))),
                ("two conflicts", reply(lost), (1, lost)),
                ("HTTP 500", reply(won(), 500), (1, lost)),
                ("an added root member", (200, {"data": {"requestTaskHandover": won()}, "errors": []}), (1, lost)),
                ("no body", (200, {}), (0, won()))):
            with self.subTest(name=name):
                self.assertIsNone(verdict(remote, command))

    def announcements(self, launch, failures, causes=CAUSES):
        """Each broken announcement is recorded with its own cause, and the host
        is collected."""
        for mode in BROKEN:
            with self.subTest(mode=mode), self.expire_partial(mode), \
                    mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)):
                self.launched = len(one_shot.HOSTS)
                failures.clear()
                with contextlib.redirect_stdout(io.StringIO()):
                    launch()
                self.assertTrue(any(re.search(causes[mode], failure) for failure in failures), failures)
                self.assert_collected(1)

    def exchanged(self, mode, launch, failures):
        """(what launch returned, what it recorded) for one host of mode."""
        self.mode(mode)
        self.launched = len(one_shot.HOSTS)
        failures.clear()
        with contextlib.redirect_stdout(io.StringIO()):
            got = launch()
        self.assert_collected(1)
        return got, list(failures)

    def test_the_served_read_of_the_session_manager(self):
        module = load("session_manager_e2e", "graphql_session_manager/e2e.py", [sys.executable, "", sys.executable, ""])
        world = types.SimpleNamespace(binary=self.binary, store=self.folder)

        def read():
            return module.served_read(world, "m")

        self.announcements(read, module.FAILURES)
        self.assertEqual(self.exchanged("ok", read, module.FAILURES), ('{"data":{}}', []))
        for mode, cause in (("bogus", "status None"), ("refused", "no connection")):
            got, failures = self.exchanged(mode, read, module.FAILURES)
            self.assertEqual(got, "")
            self.assertIn(cause, failures[0])

    def test_the_hosts_of_the_session_mutations(self):
        module = load("session_mutations_check", "graphql_session_mutations/check.py", [sys.executable])

        def send():
            return module.exchange(module.Host(self.binary, []), "{}")

        self.announcements(send, module.FAILURES)
        self.assertEqual(self.exchanged("ok", send, module.FAILURES), ((200, '{"data":{}}'), []))
        _, failures = self.exchanged("refused", send, module.FAILURES)
        self.assertIn("no connection", failures[0])

    def test_a_session_mutation_counts_only_its_reply_and_a_normal_exit(self):
        module = load("session_mutation_verdicts", "graphql_session_mutations/check.py", [sys.executable])
        settle = owned.settle
        answer = Path(f"{self.binary}.reply")
        refusal = {"errors": [{"message": "m", "extensions": {"code": "RESOLVER"}}], "data": None}

        def child(identity="2", status="completed"):
            return {"data": {"rerunSession": {"sessionId": identity, "status": status}}}

        def run(mode, payload, judge, ending=None):
            """(failures, what the host was asked for) of one host."""
            answer.write_text(json.dumps(payload))
            self.mode(mode)
            self.launched = len(one_shot.HOSTS)
            module.FAILURES.clear()
            patched = mock.patch.object(owned, "settle", ending) if ending else contextlib.nullcontext()
            with patched, contextlib.redirect_stdout(io.StringIO()):
                judge(module.Host(self.binary, []))
            self.assert_collected(1)
            return list(module.FAILURES)

        self.assertEqual(run("ok", child(), module.rerun_child), [])
        signalled = run("ok", child(), module.rerun_child, lambda *a: settle(*a)._replace(code=-9))
        self.assertRegex(signalled[0], "exit -9")
        self.assertRegex(run("mute", child(), module.rerun_child)[0], "status None")
        for wrong in (child("3"), child("2", "failed"), {"data": {"rerunSession": None}}):
            [failure] = run("ok", wrong, module.rerun_child)
            self.assertIn("typed rerun", failure)

        def execute(question):
            return lambda host: module.executed(module.exchange(host, "{}"), "1", question, "execute")

        completed = {"data": {"executeWorkflow": {"sessionId": "1", "status": "completed"}}}
        self.assertEqual(run("ok", completed, execute(None)), [])
        self.assertEqual(run("ok", refusal, execute({"id": "q"})), [])
        for payload, question in ((refusal, None), (completed, {"id": "q"}), (refusal, {})):
            self.assertEqual(len(run("ok", payload, execute(question))), 1)

        # A refused bearer ends normally: the caller judges its status.
        self.assertEqual(run("clean401", {}, lambda host: self.assertEqual(module.exchange(host, "{}")[0], 401)), [])

    def test_the_hosts_of_the_session_snapshot(self):
        module = load("snapshot_check", "graphql_session_snapshot/check.py")
        store = self.folder_named("store")

        def serve():
            return module.served(self.binary, store, 7, run_id=7)

        self.announcements(serve, module.FAILURES)
        self.assertEqual(self.exchanged("ok", serve, module.FAILURES), ((200, '{"data":{}}'), []))
        _, failures = self.exchanged("refused", serve, module.FAILURES)
        self.assertTrue(any("no connection" in failure for failure in failures), failures)

        # A second host stalls while the first is idle, and the suite raises.
        def suite(_binary):
            self.mode("idle")
            module.Host(self.binary, store, 7)
            with mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode("partial")):
                module.Host(self.binary, store, 7)
            raise RuntimeError("synthetic suite failure")

        self.launched = len(one_shot.HOSTS)
        with mock.patch.object(module, "suite", suite), \
                mock.patch.object(sys, "argv", ["check.py", str(self.binary)]), \
                contextlib.redirect_stdout(io.StringIO()), \
                self.assertRaisesRegex(RuntimeError, "synthetic suite failure"):
            module.main()
        self.assert_collected(2)

    def test_the_hosts_of_the_session_views(self):
        module = load("views_check", "graphql_session_views/check.py")
        store = self.folder_named("store")

        def serve():
            return module.serve_once(self.binary, store, 7, "family", "{ x }")

        self.announcements(serve, module.FAILURES)
        (reply, code), failures = self.exchanged("ok", serve, module.FAILURES)
        self.assertEqual((module.parse(reply), code, failures), ((200, '{"data":{}}'), 0, []))
        _, failures = self.exchanged("refused", serve, module.FAILURES)
        self.assertTrue(any("the exchange failed: no connection" in failure for failure in failures), failures)

        # Every hostile frame and the foreign credential are refused with 401.
        for mode, accepted in (("clean401", False), ("ok", True)):
            self.mode(mode)
            self.launched = len(one_shot.HOSTS)
            module.FAILURES.clear()
            with contextlib.redirect_stdout(io.StringIO()):
                module.isolation(self.binary, store, 7)
            foreign = [f for f in module.FAILURES if f.startswith("foreign credential not refused")]
            self.assertEqual(bool(foreign), accepted, module.FAILURES)
            if not accepted:
                self.assertEqual(module.FAILURES, [])
            for host in self.hosts():
                self.assertTrue(host.collected)

    def test_the_foreign_credential_needs_a_whole_refusal_and_a_clean_end(self):
        module = load("views_foreign", "graphql_session_views/check.py")
        store = self.folder_named("foreign")
        settle = owned.settle

        # Only what follows the 401 varies. A lingering host really lingers; its
        # drain deadline is shortened so that the control does not wait 45 s.
        for name, mode, ending, refused in (
                ("clean refusal", "clean401", None, True),
                ("accepted", "ok", None, False),
                ("truncated", "cut401", None, False),
                ("lingering", "linger401", lambda proc, _: settle(proc, 5.0), False),
                ("signalled", "clean401", lambda *a: settle(*a)._replace(code=-9), False)):
            with self.subTest(name=name):
                patched = mock.patch.object(owned, "settle", ending) if ending else contextlib.nullcontext()
                self.mode(mode)
                self.launched = len(one_shot.HOSTS)
                module.FAILURES.clear()
                with patched, contextlib.redirect_stdout(io.StringIO()) as output:
                    module.foreign_credential(self.binary, store, 7)
                if refused:
                    self.assertEqual(module.FAILURES, [])
                else:
                    [failure] = module.FAILURES
                    self.assertTrue(failure.startswith("foreign credential not refused cleanly"), failure)
                for host in self.hosts():
                    self.assertNotIn(host.token, output.getvalue())
                self.assert_collected(1)

    def test_the_writers_of_the_manager_checks(self):
        module = load("manager_e2e", "graphql_manager/e2e.py", [sys.executable, "", sys.executable, ""])
        world = types.SimpleNamespace(store=self.folder, runs={})

        def writer(mode):
            def launch():
                self.mode(mode)
                return module.Host(world, self.binary, "read")
            return launch

        def send():
            return module.Host(world, self.binary, "read").exchange("{}")

        self.announcements(send, module.FAILURES)
        self.assertEqual(self.exchanged("ok", send, module.FAILURES), ((200, '{"data":{}}'), []))
        _, failures = self.exchanged("refused", send, module.FAILURES)
        self.assertIn("no connection", failures[0])

        def failing():
            raise OSError("synthetic launch failure")

        self.launched = len(one_shot.HOSTS)
        with self.assertRaisesRegex(OSError, "synthetic launch failure"):
            module.contend([writer("ok"), failing], ["{}", "{}"])
        self.assert_collected(1)
        self.launched = len(one_shot.HOSTS)
        module.FAILURES.clear()
        with mock.patch.object(one_shot, "ANNOUNCE_SECONDS", 5.0), contextlib.redirect_stdout(io.StringIO()):
            replies = module.contend([writer("ok"), writer("partial")], ["{}", "{}"])
        self.assertEqual(replies[0], (200, '{"data":{}}', 0))
        self.assertEqual(replies[1][:2], (None, ""))
        self.assertTrue(any("no line in" in failure for failure in module.FAILURES), module.FAILURES)
        self.assert_collected(2)
        self.launched = len(one_shot.HOSTS)
        real, calls = one_shot.exchange, itertools.count()

        def interrupted(*args):
            if next(calls) == 0:
                raise RuntimeError("synthetic post failure")
            return real(*args)

        with mock.patch.object(one_shot, "exchange", interrupted), \
                self.assertRaisesRegex(owned.RaceFailed, "synthetic post failure"):
            module.contend([writer("ok"), writer("ok")], ["{}", "{}"])
        self.assert_collected(2)


class Races(Adapter):
    """D143: the verdict of the two manager races."""

    def test_only_one_winner_and_the_allowed_loser_pass_a_manager_race(self):
        module = load("manager_race", "graphql_manager/e2e.py", [sys.executable, "", sys.executable, ""])
        root = "retryCommunicationDelivery"
        queued = {"communicationId": "comm-7-5", "activeDeliveryAttemptId": "comm-7-6", "status": "queued"}

        def reply(value, errors=None, status=200, code=0):
            body = {"data": {root: value}}
            if errors is not None:
                body = {"data": None if value is None else {root: value},
                        "errors": [{"message": "m", "extensions": {"code": name}} for name in errors]}
            return status, json.dumps(body), code

        def verdict(*replies):
            return module.race_winner(list(replies), [root] * 2, [queued] * 2,
                                      ("SESSION_NOT_FOUND", module.OWNER_HELD))

        won = reply(queued)
        for loser in ("SESSION_NOT_FOUND", module.OWNER_HELD):
            lost = reply(None, [loser])
            self.assertEqual((verdict(won, lost), verdict(lost, won)), (0, 1))
        lost = reply(None, ["SESSION_NOT_FOUND"])
        for name, replies in (
                ("a signal after output", (won, reply(None, ["SESSION_NOT_FOUND"], code=-9))),
                ("a winner that did not exit", (reply(queued, code=None), lost)),
                ("a wrong status", (won, reply(None, ["SESSION_NOT_FOUND"], status=500))),
                ("another refusal", (won, reply(None, ["MANAGER_SESSION_MISMATCH"]))),
                ("two errors", (won, reply(None, ["SESSION_NOT_FOUND"] * 2))),
                ("a loser with data", (won, reply(queued, ["SESSION_NOT_FOUND"]))),
                ("two winners", (won, won)),
                ("no winner", (lost, lost)),
                ("another child", (reply(dict(queued, activeDeliveryAttemptId="comm-7-7")), lost)),
                ("a dead peer", (won, (None, "", -9))),
                ("no body", (won, (200, "", 0))),
                ("one reply", (won,)),
                ("an extra root", ((200, json.dumps({"data": {root: queued, "other": None}}), 0), lost)),
                ("a loser with another root", (won, (200, json.dumps(
                    {"data": {"other": None}, "errors": [{"extensions": {"code": "SESSION_NOT_FOUND"}}]}), 0)))):
            with self.subTest(name=name):
                self.assertIsNone(verdict(*replies))

    def test_the_claim_race_takes_only_the_exact_winner_in_either_order(self):
        module = load("manager_claim", "graphql_manager/e2e.py", [sys.executable, "", sys.executable, ""])
        root = "sendManagerMessage"
        claim = {"won": 7}

        class World:
            runs = {7: {"W": "w-7"}, 8: {"W": "w-8"}}

            def __init__(world, name):
                pass

            def park(world, rid=7):
                return world

            def input(world, rid=7, **extra):
                return {"workflowExecutionId": str(rid), **extra}

            def counts(world):
                return 1, 1, 1

            def rows(world, sql):
                return [("m", str(claim["won"]))]

        def accepted(rid, **change):
            return dict({"accepted": True, "managerMessageId": f"comm-{rid}-1", "parsedIntent": [],
                         "createdCommunicationIds": [f"comm-{rid}-1"], "queuedNodeIds": [],
                         "rejectionReason": None, "workflowId": f"w-{rid}", "workflowExecutionId": str(rid),
                         "managerSessionId": "m"}, **change)

        def won(value):
            return 200, json.dumps({"data": {root: value}}), 0

        def lost(data):
            return 200, json.dumps({"data": data, "errors": [
                {"message": "m", "extensions": {"code": "MANAGER_SESSION_MISMATCH"}}]}), 0

        refusal = ({"errors": [{"extensions": {"code": "MANAGER_SESSION_MISMATCH"}}]}, "")

        def failures(order, replies):
            claim["won"] = order
            module.FAILURES.clear()
            with mock.patch.object(module, "World", World), \
                    mock.patch.object(module, "contend", lambda writers, bodies: replies), \
                    mock.patch.object(module, "mutate", lambda *a, **k: refusal), \
                    contextlib.redirect_stdout(io.StringIO()):
                module.claim_race_flow()
            return list(module.FAILURES)

        # Both orders of the claim with the same stored rows.
        for winner, other in ((7, 8), (8, 7)):
            def pair(first, second=lost(None)):
                replies = [first, second]
                return replies if winner == 7 else replies[::-1]

            for data in (None, {root: None}):
                self.assertEqual(failures(winner, pair(won(accepted(winner)), lost(data))), [])
            for name, first, second in (
                    ("1 is not true", won(accepted(winner, accepted=1)), lost(None)),
                    ("the other run", won(accepted(other)), lost(None)),
                    ("a loser with a different root", won(accepted(winner)), lost({"replayCommunication": None}))):
                with self.subTest(winner=winner, name=name):
                    self.assertEqual(len(failures(winner, pair(first, second))), 1)
        module.FAILURES.clear()


# A one-shot host that writes its launch bearer, or with a mode that ends in
# "clean" a fixed line, to stderr before anything else. "refuse" then exits 1,
# "partial" holds a partial URL, "exit" announces and exits 0, any other mode
# announces and stays.
ECHOER = r"""
import os, socket, sys, time
mode = open(os.path.abspath(sys.argv[0]) + ".mode").read()
secret = sys.stdin.readline().strip()
sys.stderr.write("clean-bytes" if mode.endswith("clean") else secret)
sys.stderr.flush()
if mode.startswith("noisy"):
    print("noise", flush=True)
    sys.exit(1)
if mode.startswith("refuse"):
    sys.exit(3 if mode.startswith("refuse3") else 1)
if mode.startswith("partial"):
    sys.stdout.write("http://127")
    sys.stdout.flush()
    time.sleep(120)
server = socket.socket()
server.bind(("127.0.0.1", 0))
server.listen(1)
sys.stdout.write("http://127.0.0.1:%d/graphql\n" % server.getsockname()[1])
sys.stdout.flush()
if mode.startswith("exit"):
    os._exit(0)
time.sleep(120)
"""


class Echoes(Adapter):
    """D145: a bearer that a child wrote is nowhere in what stays of it."""

    def setUp(self):
        super().setUp()
        self.echoer = script(self.folder, ECHOER, "echoer")

    def host(self, mode, **how):
        Path(f"{self.echoer}.mode").write_text(mode)
        seconds = 5.0 if mode.startswith("partial") else 60.0
        return one_shot.Host([str(self.echoer)], {"PATH": "/usr/bin:/bin"}, self.folder, seconds=seconds, **how)

    def kept(self, host):
        """Everything a caller can still read of a reaped child."""
        first = owned.collected(host.proc)
        self.assertIsNotNone(first)
        return [repr(host.ended), repr(host.left), repr(host.failure), host.line, repr(first),
                repr(owned.settle(host.proc)), repr(owned.reap([host.proc]))]

    def assert_withheld(self, host, marker):
        for text in self.kept(host):
            self.assertNotIn(marker, text)
        self.assertTrue(host.echoed)

    def drain_fails(self, mode):
        host = self.host(mode)
        with mock.patch.object(one_shot, "exchange", side_effect=RuntimeError("synthetic client failure")), \
                self.assertRaisesRegex(owned.RaceFailed, "synthetic client failure"):
            host.request(b"x", 5.0)
        return host

    def paths(self, mode):
        """(name, host) after each way a child can end."""
        refused = self.host(mode.format("refuse"), refusable=True)
        refused.finish()
        yield "allowed refusal", refused
        yield "failed announcement", self.host(mode.format("partial"))
        yield "refusal that was not allowed", self.host(mode.format("refuse"))
        ended = self.host(mode.format("exit"))
        ended.finish()
        yield "finish", ended
        unused = self.host(mode.format("stay"))
        # The line was read, and the echo was written before it.
        unused.close()
        yield "unused close", unused
        yield "drain exception", self.drain_fails(mode.format("stay"))

    def test_a_launch_bearer_stays_nowhere(self):
        for name, host in self.paths("{}"):
            with self.subTest(path=name):
                self.assert_withheld(host, host.token)

    def test_clean_bytes_stay_unchanged(self):
        for name, host in self.paths("{}-clean"):
            with self.subTest(path=name):
                self.assertFalse(host.echoed)
                self.assertEqual(owned.settle(host.proc).err, b"clean-bytes")
                [left] = owned.reap([host.proc])
                self.assertEqual(left.err, b"clean-bytes")

    def test_a_request_bearer_stays_nowhere(self):
        other = hashlib.sha256(b"a request bearer").hexdigest()
        self.mode("bearer401err")
        host = one_shot.Host([str(self.binary)], {"PATH": "/usr/bin:/bin"}, self.folder)
        answer = host.send("{}", token=other)
        self.assertTrue(answer.echoed)
        self.assert_withheld(host, other)

    def test_the_operations_refusals_demand_a_preflight_refusal(self):
        module = load("operations_refusals", "graphql_operations/check.py")
        case = types.SimpleNamespace(store=Path(tempfile.mkdtemp(dir=SCRATCH)))
        for mode, want in (("refuse-clean", []), ("noisy-clean", ["b: used run ID: not a preflight refusal"]),
                           ("refuse3-clean", ["b: used run ID: not a preflight refusal"])):
            Path(f"{self.echoer}.mode").write_text(mode)
            module.h.FAILURES.clear()
            with self.subTest(mode=mode), contextlib.redirect_stdout(io.StringIO()), \
                    mock.patch.object(one_shot, "ANNOUNCE_SECONDS", 20.0):
                module.refused_unchanged(self.echoer, case, [], "b", "used run ID")
                self.assertEqual(module.h.FAILURES, want)

    def test_a_preflight_refusal_is_exit_1_without_a_byte(self):
        module = load("launch_refusals", "graphql_launch/check.py")
        for mode, want in (("refuse-clean", True), ("refuse3-clean", False), ("noisy-clean", False),
                           ("stay-clean", False)):
            Path(f"{self.echoer}.mode").write_text(mode)
            module.FAILURES.clear()
            with self.subTest(mode=mode), mock.patch.object(module.one_shot, "ANNOUNCE_SECONDS", 20.0):
                if mode == "stay-clean":
                    # An endpoint was announced: finish() waits for an exit.
                    with mock.patch.object(module.Host, "finish", lambda *_: (None, "", "")):
                        self.assertIs(module.refused_before_endpoint(self.echoer, []), want)
                else:
                    self.assertIs(module.refused_before_endpoint(self.echoer, []), want)


class Transports(Adapter):
    """D120 and D121: each harness bounds its announcement, its exchange and the
    end of its host, and owns the host on every path."""

    BODY = '{"query":"{ x }"}'

    def drive(self, module, launch, failures):
        for mode in (*BROKEN, "refused", "ok"):
            seconds = self.mode(mode)
            patches = [mock.patch.object(one_shot, "ANNOUNCE_SECONDS", seconds)]
            if hasattr(module, "ANNOUNCE_SECONDS"):
                patches.append(mock.patch.object(module, "ANNOUNCE_SECONDS", seconds))
            with self.subTest(mode=mode), self.expire_partial(mode), contextlib.ExitStack() as stack, \
                    contextlib.redirect_stdout(io.StringIO()):
                for patch in patches:
                    stack.enter_context(patch)
                self.launched = len(one_shot.HOSTS)
                failures.clear()
                trip = launch().round_trip(self.BODY)
                if mode in BROKEN:
                    self.assertRegex(trip.failure, CAUSES[mode])
                elif mode == "refused":
                    self.assertIn("no connection", trip.failure)
                else:
                    self.assertEqual((trip.status, trip.body, trip.code, trip.failure),
                                     (200, '{"data":{}}', 0, None))
                    self.assertEqual(failures, [])
                self.assert_collected(1)

    def test_the_session_diff_launcher(self):
        module = load("diff_transport", "graphql_diff/check.py")
        self.drive(module, lambda: module.Host(self.binary, self.folder, 1, 2, module.token()), module.FAILURES)

    def test_the_launch_launcher(self):
        module = load("launch_transport", "graphql_launch/check.py")
        self.drive(module, lambda: module.Host(self.binary, [], module.tok()), module.FAILURES)

    def rerun(self):
        return load("rerun_transport", "graphql_rerun/check.py", [sys.executable, sys.executable])

    def test_the_rerun_launcher(self):
        module = self.rerun()
        self.drive(module, lambda: module.Host(self.binary, []), module.FAILURES)

    def work_detail(self):
        return load("detail_transport", "graphql_work_detail/check.py")

    def test_the_work_detail_launcher_of_both_profiles(self):
        module = self.work_detail()
        for args in (module.show_args(self.folder, "topic:a", 1), module.lanes_args(self.folder, "topic:a")):
            with self.subTest(profile=args[1]):
                self.drive(module, lambda: module.Host(self.binary, args, module.token()), module.FAILURES)

    def callers(self):
        """(failures, ask) of the events and the models harness."""
        events = load("events_transport", "graphql_events/check.py")
        models = load("models_transport", "graphql_models/check.py")
        gate = models.Gate(str(self.binary), {"PATH": "/usr/bin:/bin"}, self.folder)
        return (("events", events.se.FAILURES, lambda **how: events.one(self.binary, self.folder, 7, "{ x }", **how)),
                ("models", models.FAILURES, lambda **how: gate.one(self.folder, 7, "{ x }", **how)))

    def test_the_events_and_models_callers(self):
        for name, failures, ask in self.callers():
            for mode in (*BROKEN, "refused", "clean401", "ok"):
                with self.subTest(caller=name, mode=mode), self.expire_partial(mode), \
                        contextlib.redirect_stdout(io.StringIO()), \
                        mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)):
                    self.launched = len(one_shot.HOSTS)
                    failures.clear()
                    status, parsed, code = ask(bearer="0" * 64 if mode == "clean401" else None)
                    if mode in BROKEN:
                        self.assertRegex(failures[0], CAUSES[mode])
                    elif mode == "refused":
                        self.assertIn("no connection", failures[0])
                    else:
                        # A wrong bearer is a refusal of the host, not a failure.
                        want = 401 if mode == "clean401" else 200
                        self.assertEqual((status, parsed, code, failures), (want, {"data": {}}, 0, []))
                    self.assert_collected(1)

    def held_fixture(self):
        """(HOME, its owner, the fixture): a ready fixture that holds its lock."""
        home = Path(tempfile.mkdtemp(dir=SCRATCH))
        launches = owned.Launches(home, grace=5.0, limit=10.0)
        self.addCleanup(launches.close)
        body = owned.FIXTURE_PRELUDE + "open(os.path.join(_home, 'launch-K'), 'w').write('1')\ntime.sleep(300)\n"
        process = launches.start([sys.executable, "-c", body], env={"HOME": str(home)})
        launches.launched("K", process)
        self.assertTrue(lock_held(home))
        return home, launches, process

    def assert_released(self, home, process):
        self.assertIsNotNone(owned.collected(process))
        for stream in (process.stdout, process.stderr):
            self.assertTrue(stream is None or stream.closed)
        self.assertFalse(lock_held(home))

    def test_a_held_fixture_ends_with_the_owner_of_the_events_and_models_callers(self):
        events = load("events_fixtures", "graphql_events/check.py")
        models = load("models_fixtures", "graphql_models/check.py")
        round_trip = one_shot.Host.round_trip

        def assert_teardown_order(trace):
            self.assertEqual(trace, ["case failed", "drain", "cleanup"])

        cases = itertools.product(
            ("events", "models"), (("partial", "no line in"), ("refused", "no connection")), (True, False), (0,))
        leak_case = ("models", ("refused", "no connection"), True, 1)
        owner_failure = "an owner process outlived its case"
        for caller, (mode, cause), released, drain_count in itertools.chain(cases, (leak_case,)):
            home, launches, process = self.held_fixture()
            held, closed, teardown = [], [], []

            def watched(host, *args, **kwargs):
                held.append(lock_held(home))
                return round_trip(host, *args, **kwargs)

            def release():
                if released:
                    closed.append(launches.close()[1])

            def case(gate, _fixtures):
                gate.one(self.folder, 7, "{ x }")
                teardown.append("case failed")
                raise RuntimeError("synthetic case failure")

            def drain():
                teardown.append("drain")
                return drain_count

            def cleanup():
                teardown.append("cleanup")
                release()

            self.launched = len(one_shot.HOSTS)
            with self.subTest(caller=caller, mode=mode, released=released, drain_count=drain_count), \
                    self.expire_partial(mode), \
                    mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)), \
                    mock.patch.object(one_shot.Host, "round_trip", watched), \
                    contextlib.redirect_stdout(io.StringIO()):
                if caller == "events":
                    failures = events.se.FAILURES
                    failures.clear()
                    events.one(self.binary, self.folder, 7, "{ x }")
                    self.assert_collected(1)
                    release()
                else:
                    failures = models.FAILURES
                    failures.clear()
                    mc = types.SimpleNamespace(ENV={"PATH": "/usr/bin:/bin"}, WORK=self.folder, cleanup=cleanup)
                    lp = types.SimpleNamespace(drain=drain)
                    with mock.patch.object(models, "load", side_effect=[mc, lp]), \
                            mock.patch.object(models, "v2_case", case), \
                            self.assertRaisesRegex(RuntimeError, "synthetic case failure"):
                        models.run_binary(str(self.binary))
                    self.assert_collected(1)
                    assert_teardown_order(teardown)
                    with self.assertRaises(AssertionError):
                        assert_teardown_order(teardown[:1] + teardown[2:])
                    with self.assertRaises(AssertionError):
                        assert_teardown_order([teardown[0], teardown[2], teardown[1]])
                    if drain_count:
                        self.assertEqual(failures[1:], [owner_failure])
                    else:
                        self.assertNotIn(owner_failure, failures)
                self.assertRegex(failures[0], cause)
                self.assertEqual(held, [True])
                if released:
                    self.assertEqual(closed, [[]])
                    self.assert_released(home, process)
                else:
                    # An owner that does not release does not pass.
                    self.assertEqual(closed, [])
                    self.assertIsNone(owned.collected(process))
                    self.assertTrue(lock_held(home))
                    with self.assertRaises(AssertionError):
                        self.assert_released(home, process)
            launches.close()

    def test_the_document_loopback_counts_only_a_complete_healthy_exchange(self):
        module = load("document_loopback", "graphql_document/check.py")
        module.PRODUCT_ENV, module.HOME = {"PATH": "/usr/bin:/bin"}, self.folder
        settle = owned.settle
        for mode, change, cause in (("ok", {}, None), *((name, {}, CAUSES[name]) for name in BROKEN),
                                    ("refused", {}, "no connection"), ("bogus", {}, "status None"),
                                    ("ok", {"code": 3}, "exit 3")):
            with self.subTest(mode=mode, change=change), self.expire_partial(mode), \
                    contextlib.redirect_stdout(io.StringIO()), \
                    mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode(mode)), \
                    mock.patch.object(owned, "settle", side_effect=lambda *a: settle(*a)._replace(**change)):
                self.launched = len(one_shot.HOSTS)
                module.FAILURES.clear()
                got = module.loopback(self.binary, [], "{ x }", "", "")
                if cause is None:
                    self.assertEqual((got, module.FAILURES), ({"data": {}}, []))
                else:
                    self.assertIsNone(got)
                    self.assertRegex(module.FAILURES[0], cause)
                self.assert_collected(1)

    # The same body of 11 bytes under each length field.
    FRAMES = (("zero", "0", one_shot.SURPLUS), ("short", "5", one_shot.SURPLUS), ("long", "100", one_shot.CUT),
              ("missing", "", one_shot.UNFRAMED), ("not decimal", "+11", one_shot.UNFRAMED),
              ("hex", "0xb", one_shot.UNFRAMED), ("twice", "11,11", one_shot.UNFRAMED),
              ("coded", "11,TE", one_shot.UNFRAMED), ("exact", "11", None))

    def test_only_an_exactly_framed_reply_is_complete(self):
        module = load("document_framing", "graphql_document/check.py")
        module.PRODUCT_ENV, module.HOME = {"PATH": "/usr/bin:/bin"}, self.folder
        for name, lengths, cause in self.FRAMES:
            with self.subTest(single=name), contextlib.redirect_stdout(io.StringIO()):
                self.mode("len:" + lengths)
                self.launched = len(one_shot.HOSTS)
                module.FAILURES.clear()
                got = module.loopback(self.binary, [], "{ x }", "", "")
                if cause is None:
                    self.assertEqual((got, module.FAILURES), ({"data": {}}, []))
                else:
                    self.assertIsNone(got)
                    self.assertIn(cause, module.FAILURES[0])
                self.assert_collected(1)

        # The concurrent reader judges each reply by the same rule.
        replies = []
        for _, lengths, _ in self.FRAMES:
            fields = [b"Transfer-Encoding: chunked" if part == "TE" else b"Content-Length: " + part.encode()
                      for part in lengths.split(",") if part]
            replies.append(b"HTTP/1.1 200 OK\r\n" + b"".join(f + b"\r\n" for f in fields) + b'\r\n{"data":{}}')
        pairs = [socket.socketpair() for _ in replies]
        try:
            for (_, writer), reply in zip(pairs, replies):
                writer.sendall(reply)
                writer.close()
            read = one_shot.gather([reader for reader, _ in pairs], time.monotonic() + 30)
        finally:
            for reader, writer in pairs:
                reader.close()
                writer.close()
        self.assertEqual(read, [(reply, cause) for reply, (_, _, cause) in zip(replies, self.FRAMES)])
        self.assertIsNone(one_shot.framing(b""))
        self.assertEqual(one_shot.framing(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n"), one_shot.CUT)

        # A multibyte reply counts its bytes, and the variables go out verbatim.
        answer = '{"data":{"caf\u00e9":"\u2713"}}'.encode()
        Path(f"{self.binary}.reply").write_bytes(answer)
        self.mode("ok")
        self.launched = len(one_shot.HOSTS)
        module.FAILURES.clear()
        got = module.loopback(self.binary, [], "{ x(a: \"\u00e9\") }", "", '{"a":1,"a":2}')
        self.assertEqual((got, module.FAILURES), ({"data": {"caf\u00e9": "\u2713"}}, []))
        request = Path(f"{self.binary}.got").read_bytes().partition(b"\r\n\r\n")[2]
        self.assertTrue(request.endswith(b',"variables":{"a":1,"a":2}}'), request)
        self.assert_collected(1)

    def test_the_second_connection_after_a_spent_attempt_is_made(self):
        module = load("diff_spent", "graphql_diff/check.py")
        self.mode("clean401")
        self.launched = len(one_shot.HOSTS)
        with mock.patch.object(one_shot, "exchange", wraps=one_shot.exchange) as wire:
            module.spent_attempt(self.binary, self.folder)
        self.assertEqual(wire.call_count, 2)
        self.assertEqual(module.FAILURES, [])
        self.assert_collected(1)

    def test_a_stalled_host_during_contention_leaves_no_writer_or_fixture(self):
        module = load("diff_contention", "graphql_diff/check.py")
        home = Path(tempfile.mkdtemp(dir=SCRATCH))
        writer_script = script(self.folder, WRITER, "writer")
        with mock.patch.object(one_shot, "ANNOUNCE_SECONDS", self.mode("partial")), \
                self.assertRaisesRegex(RuntimeError, "synthetic stall"), \
                module.gated_writer([str(writer_script), str(home), owned.FIXTURE_PRELUDE], home) as writer:
            owned.wait_marker(home / "launch-K", writer, 20.0)
            with module.Host(self.binary, self.folder, 1, 2, module.token()) as host:
                self.assertIsNone(host.port)
                raise RuntimeError("synthetic stall")
        self.assertIsNotNone(owned.collected(writer))
        owned.wait_unlocked(home, 5.0)
        self.assertEqual(module.FAILURES, [])

    def test_the_operations_entry_point_reaps_a_pending_host(self):
        module = load("operations_entry", "graphql_operations/check.py")
        h = module.h
        cases = ("verified_prefix_regression", "prefix_history_oracle", "empty_objects", "other_identity",
                 "failed_child", "disconnected_rerun", "object_refusals", "public_boundary", "replay_model",
                 "prefix_product_controls")
        for interrupted, leaked in ((False, False), (True, False), (False, True)):
            self.mode("ok")
            self.launched = len(one_shot.HOSTS)
            h.FAILURES.clear()
            h.LEAKS.clear()

            def pending(*_):
                host = h.Host(self.binary, [], h.tok())
                self.assertIsNotNone(host.port, host.failure)
                if leaked:
                    h.LEAKS.append(("synthetic-marker", "a synthetic-marker on a stream"))
                if interrupted:
                    raise RuntimeError("synthetic operations failure")

            out = io.StringIO()
            with self.subTest(interrupted=interrupted, leaked=leaked), \
                    mock.patch.object(h, "RUN", Path(tempfile.mkdtemp(dir=SCRATCH))), \
                    contextlib.redirect_stdout(out), contextlib.ExitStack() as stack:
                calls = mock.Mock()
                main = stack.enter_context(mock.patch.object(module, "main", side_effect=pending))
                calls.attach_mock(main, "main")
                for name in cases:
                    stage = stack.enter_context(mock.patch.object(module, name))
                    calls.attach_mock(stage, name)
                binary = self.binary
                sub = h.RUN / "binary0"
                name = Path(binary).parent.name
                if interrupted:
                    with self.assertRaisesRegex(RuntimeError, "synthetic operations failure"):
                        module.run([binary])
                    self.assertEqual(h.FAILURES, [])
                elif leaked:
                    with self.assertRaises(SystemExit) as ended:
                        module.run([binary])
                    self.assertEqual(ended.exception.code, 1)
                    self.assertEqual(h.FAILURES, ["a token appeared on a host stream"])
                else:
                    module.run([binary])
                    self.assertIn("graphql operations acceptance ok", out.getvalue())
                    self.assertEqual(h.FAILURES, [])
                self.assert_collected(1)
                actual_calls = list(calls.mock_calls)
                if interrupted:
                    self.assertEqual(actual_calls, [mock.call.main(binary, sub)])
                else:
                    self.assertEqual(actual_calls, [
                        mock.call.main(binary, sub),
                        mock.call.verified_prefix_regression(binary, sub, name),
                        mock.call.prefix_history_oracle(binary, sub, name),
                        mock.call.empty_objects(binary, sub, name),
                        mock.call.other_identity(binary, sub, name),
                        mock.call.failed_child(binary, sub, name),
                        mock.call.disconnected_rerun(binary, sub, name),
                        mock.call.object_refusals(binary, sub, name),
                        mock.call.public_boundary(),
                        mock.call.replay_model(),
                        mock.call.prefix_product_controls(binary),
                    ])

    def test_the_launch_contenders_are_both_owned(self):
        module = load("launch_contenders", "graphql_launch/check.py")
        args = []
        self.mode("ok")
        real, calls = module.Host, itertools.count()

        def second_fails(*how):
            if next(calls) == 1:
                raise OSError("synthetic launch failure")
            return real(*how)

        self.launched = len(one_shot.HOSTS)
        with mock.patch.object(module, "Host", second_fails), self.assertRaisesRegex(OSError, "synthetic launch"):
            module.contenders(self.binary, args, "1")
        self.assert_collected(1)
        self.launched = len(one_shot.HOSTS)
        with mock.patch.object(module, "mutation", side_effect=RuntimeError("synthetic send failure")), \
                self.assertRaisesRegex(RuntimeError, "synthetic send failure"):
            module.contenders(self.binary, args, "1")
        self.assert_collected(2)

        def answered(data, status=200, code=0):
            return (status, json.dumps(data), data), code

        typed = answered({"data": {"launchWorkflow": {"sessionId": "1", "revision": "3", "waiting": False,
                                                      "cause": "succeeded"}}})
        refused = answered({"data": None, "errors": [{"extensions": {"code": "RESOLVER"}}]})
        self.assertTrue(module.one_launch_one_refusal([typed, refused], "1"))
        self.assertTrue(module.one_launch_one_refusal([refused, typed], "1"))
        for name, outcomes in (("a dead peer", [typed, (None, -9)]), ("two launches", [typed, typed]),
                               ("two refusals", [refused, refused]),
                               ("a refusal that crashed", [typed, (refused[0], -11)]),
                               ("an untyped launch", [answered({"data": {"launchWorkflow": {}}}), refused]),
                               ("another run", [answered({"data": {"launchWorkflow": dict(
                                   typed[0][2]["data"]["launchWorkflow"], sessionId="2")}}), refused]),
                               ("one contender", [typed])):
            with self.subTest(name=name):
                self.assertFalse(module.one_launch_one_refusal(outcomes, "1"))

    def test_a_held_rerun_socket_and_an_unwanted_exit_are_failures(self):
        module = self.rerun()
        self.mode("idle")
        self.launched = len(one_shot.HOSTS)
        with contextlib.redirect_stdout(io.StringIO()), mock.patch.object(module, "FAST", 3.0):
            trip = module.Host(self.binary, []).round_trip(self.BODY, seconds=3.0)
        self.assertIn("did not end in time", trip.failure)
        self.assert_collected(1)
        settle = owned.settle
        # 42 is the injected crash and nothing else.
        for change, exits, passes in (({}, (0, 1), True), ({"code": 42}, (42,), True), ({"code": 42}, (0, 1), False),
                                      ({}, (42,), False), ({"code": -9}, (0, 1), False)):
            self.mode("ok")
            module.FAILURES.clear()
            with self.subTest(change=change, exits=exits), contextlib.redirect_stdout(io.StringIO()), \
                    mock.patch.object(owned, "settle", side_effect=lambda *a: settle(*a)._replace(**change)):
                module.exchange(module.Host(self.binary, []), "{}", exits=exits)
            self.assertEqual(module.FAILURES == [], passes, module.FAILURES)

    def test_an_interrupt_during_the_commit_wait_closes_the_held_socket(self):
        module = self.rerun()
        case = module.Case(self.binary)
        journal = Path(tempfile.mkdtemp(dir=SCRATCH)) / "journal"
        profiles = (("--rerun", module.serve_rerun_tail(case, "1", "2", "start", "5"),
                     module.rerun_doc("1", "2", "start", "5")),
                    ("--lineage", module.serve_lineage_tail(case, "2"), module.lineage_doc("2")))
        connect, wait_for = socket.create_connection, module.wait_for

        class Client:
            def __init__(client, *args, **kwargs):
                client.socket, client.sent = connect(*args, **kwargs), None
                clients.append(client)

            def __enter__(client):
                return client

            def __exit__(client, *_):
                client.socket.close()

            def sendall(client, data):
                client.socket.sendall(data)
                client.sent = data

        def state():
            [client] = clients
            return client.sent, client.socket.fileno() >= 0

        def interrupted(path):
            seen.append(state())
            raise RuntimeError("synthetic commit wait interrupt")

        def committing(path):
            seen.append(state())
            path.touch()
            return wait_for(path)

        for profile, tail, document in profiles:
            self.assertEqual([name for name, *_ in profiles if name in tail], [profile])
            self.launched = len(one_shot.HOSTS)
            with self.subTest(profile=profile, mode="partial"), self.expire_partial("partial"), \
                    mock.patch.object(module, "ANNOUNCE_SECONDS", self.mode("partial")), \
                    module.Host(self.binary, tail) as host:
                self.assertEqual(host.proc.args[1:], [str(word) for word in tail])
                self.assertIsNone(host.port)
                self.assertRegex(host.failure, CAUSES["partial"])
                self.assert_collected(1)
            for wait in (interrupted, committing):
                self.mode("disconnect")
                journal.unlink(missing_ok=True)
                self.launched = len(one_shot.HOSTS)
                clients, seen = [], []
                before = threading.active_count()
                with self.subTest(profile=profile, wait=wait.__name__), \
                        mock.patch.object(module.socket, "create_connection", Client), \
                        mock.patch.object(module, "wait_for", wait), module.Host(self.binary, tail) as host:
                    self.assertEqual(host.proc.args[1:], [str(word) for word in tail])
                    body = host.bytes_of(document)
                    if wait is interrupted:
                        with self.assertRaisesRegex(owned.RaceFailed, "synthetic commit wait interrupt"):
                            module.disconnect_after_commit(host, document, journal)
                    else:
                        self.assertEqual(module.disconnect_after_commit(host, document, journal), ([True], None, 0))
                    # Before the context of the host could close anything.
                    self.assertEqual(seen, [(body, True)])
                    self.assertEqual(clients[0].socket.fileno(), -1)
                    self.assert_collected(1)
                    self.assertEqual(threading.active_count(), before)

    def test_the_rerun_race_joins_its_workers_and_reaps_every_host(self):
        module = self.rerun()
        stalled = script(self.folder, HOST, "stalled")
        Path(f"{stalled}.mode").write_text("idle")
        self.mode("ok")

        def launch(binary=self.binary):
            return lambda: module.Host(binary, [])

        threads = []

        def recorded(**how):
            threads.append(threading.Thread(**how))
            return threads[-1]

        def second_fails(**how):
            if threads:
                raise RuntimeError("synthetic start failure")
            return recorded(**how)

        start = threading.Thread.start
        starts = []

        def counted(thread):
            start(thread)
            starts.append((thread, 1 + sum(other.is_alive() for other, _ in starts)))

        def quiet(count):
            self.assertFalse(any(thread.is_alive() for thread in threads))
            self.assert_collected(count)
            threads.clear()
            self.launched = len(one_shot.HOSTS)

        self.launched = len(one_shot.HOSTS)
        with contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(RuntimeError, "synthetic start failure"):
                module.contend([launch()] * 3, self.BODY, second_fails)
            quiet(3)
            # Three requests are in flight at once, under stderr pressure, over
            # two threads in all, counting any that a worker would start.
            self.mode("held3")
            with mock.patch.object(threading.Thread, "start", counted):
                trips = module.contend([launch()] * 3, self.BODY)
            self.assertEqual([(t.status, t.code, t.failure) for t in trips], [(200, 0, None)] * 3, trips)
            self.assertEqual((len(starts), max(live for _, live in starts)), (2, 2))
            self.assertFalse(any(thread.is_alive() for thread, _ in starts))
            self.assertEqual(module.FAILURES, [])
            quiet(3)
            self.mode("ok")
            with mock.patch.object(one_shot, "dispatch", side_effect=RuntimeError("synthetic send failure")), \
                    self.assertRaisesRegex(owned.RaceFailed, "synthetic send failure"):
                module.contend([launch()] * 3, self.BODY, recorded)
            self.assertEqual(len(threads), 2)
            quiet(3)
            with mock.patch.object(module, "FAST", 3.0):
                trips = module.contend([launch(), launch(stalled), launch()], self.BODY, recorded)
            self.assertIn("did not end in time", trips[1].failure)
            self.assertEqual([t.failure for t in (trips[0], trips[2])], [None, None])
            self.assertFalse(module.one_winner(trips, "2"))
            quiet(3)
            # One announced port that stays listening is found, and every port
            # of the race is still probed.
            listeners = []
            self.addCleanup(lambda: [listener.close() for listener in listeners])

            class Rebound(module.Host):
                def close(host):
                    super().close()
                    if not listeners:
                        listener = socket.socket()
                        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                        listener.bind(("127.0.0.1", host.port))
                        listener.listen(1)
                        listeners.append(listener)

            module.FAILURES.clear()
            with mock.patch.object(module, "check_listener_closed", wraps=module.check_listener_closed) as probed:
                trips = module.contend([lambda: Rebound(self.binary, [])] + [launch()] * 2, self.BODY, recorded)
            self.assertEqual([(t.status, t.code, t.failure) for t in trips], [(200, 0, None)] * 3, trips)
            self.assertEqual(probed.call_count, 3)
            port = listeners[0].getsockname()[1]
            self.assertEqual(module.FAILURES, [f"the listener on port {port} is still open after exit"])
            quiet(3)

        def trip(body, status=200, code=0, failure=None):
            return one_shot.Trip(status, body, "", failure, code, "", "")

        won, lost = trip('{"data":{"workflowRerun":"2"}}'), trip(module.REFUSAL)
        self.assertTrue(module.one_winner([lost, won, lost], "2"))
        for name, trips in (("an empty loser", [won, lost, trip("", status=None)]),
                            ("a crashed loser", [won, lost, trip(module.REFUSAL, code=-9)]),
                            ("a cut reply", [won, lost, trip(module.REFUSAL, failure="the reply was cut")]),
                            ("another refusal", [won, lost, trip('{"errors":[]}')]),
                            ("two winners", [won, won, lost]), ("no winner", [lost, lost, lost]),
                            ("an unreached contender", [won, lost, None])):
            with self.subTest(name=name):
                self.assertFalse(module.one_winner(trips, "2"))

    def test_a_raise_after_the_board_swap_reaps_the_host(self):
        module = self.work_detail()
        swap = Path(tempfile.mkdtemp(dir=SCRATCH))
        self.mode("ok")
        self.launched = len(one_shot.HOSTS)
        args = module.show_args(swap, "topic:a", 1)
        with mock.patch.object(module, "Board", side_effect=SystemExit("synthetic fixture failure")), \
                self.assertRaisesRegex(SystemExit, "synthetic fixture failure"):
            module.swapped_request(self.binary, args, "{ x }", swap, Path(f"{swap}-old"), "topic:b", "swap")
        self.assert_collected(1)

    def test_a_failed_work_detail_transport_is_not_an_answer_without_data(self):
        module = self.work_detail()
        self.mode("refused")
        self.launched = len(one_shot.HOSTS)
        with contextlib.redirect_stdout(io.StringIO()):
            module.expect_refused(self.binary, module.lanes_args(self.folder, "topic:a"), "{ x }", "control")
        self.assertTrue(any("the exchange failed: no connection" in failure for failure in module.FAILURES),
                        module.FAILURES)
        self.assert_collected(1)


# A writer at its gate: its fixture, in another session, holds the lock of the
# HOME in argv[1] and writes launch-K. argv[2] is owned.FIXTURE_PRELUDE.
WRITER = r"""
import subprocess, sys, time
body = sys.argv[2] + "open(os.path.join(_home, 'launch-K'), 'w').write('1')\ntime.sleep(300)\n"
subprocess.Popen([sys.executable, "-c", body], env={"HOME": sys.argv[1]}, start_new_session=True)
time.sleep(300)
"""


# `noko serve` for tests/web_auth_accounts: the file mode in its folder decides.
SERVE = r"""
import os, sys, time
mode = open("mode").read()
if mode == "silent":
    time.sleep(120)
if mode == "stall":
    sys.stdout.write("http://127.0.0.1:12"); sys.stdout.flush(); time.sleep(120)
if mode == "eof":
    sys.stdout.write("http://127.0.0.1:12"); sys.stdout.flush(); sys.exit(1)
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
        for mode, seconds, cause in (("silent", 10.0, "no line in"), ("stall", 10.0, "no line in"),
                                     ("eof", 60.0, "end of output before a line"),
                                     ("badport", 60.0, "not a loopback URL")):
            (second.root / "mode").write_text(mode)
            with mock.patch.object(module, "START_SECONDS", seconds), \
                    mock.patch.object(module.owned, "reap", wraps=owned.reap) as reaped, \
                    self.assertRaisesRegex(owned.NotReady, cause):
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
        for out, then, seconds, cause in (
                ("", "time.sleep(120)", 5.0, "no line in"), ("Drone: a", "time.sleep(120)", 5.0, "no line in"),
                ("Drone: a", "sys.exit(0)", 60.0, "end of output before a line"),
                ("a" * 5000 + "\n", "time.sleep(120)", 60.0, "a line longer than")):
            with self.subTest(out=out[:20], then=then), mock.patch.object(self.module, "LINE_SECONDS", seconds):
                process = world.start(sys.executable, "-B", "-c", write.format(out, then))
                with self.assertRaisesRegex(owned.NotReady, cause):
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


    def test_the_launches_are_those_of_the_accepted_submissions(self):
        done = [{"id": "a", "state": 3}, {"id": "b", "state": 3}, {"id": "c", "state": 4}]
        sent = [("a", "/w/s0"), ("b", "/w/s1"), ("c", "/w/s3")]

        def failures(sent, rows, launched):
            self.module.failures.clear()
            with contextlib.redirect_stdout(io.StringIO()):
                self.module.d16_launches(sent, rows, launched)
            return list(self.module.failures)

        # c was cancelled before its start, and may as well have started.
        self.assertEqual(failures(sent, done, ["/w/s1", "/w/s0"]), [])
        self.assertEqual(failures(sent, done, ["/w/s0", "/w/s1", "/w/s3"]), [])
        # The same total: one launch repeated and another omitted.
        self.assertEqual(failures(sent, done, ["/w/s0", "/w/s0"]),
                         ["D16 no drone is launched twice", "D16 completed drones were launched"])
        twice = [("a", "/w/s0"), ("a", "/w/s1"), ("c", "/w/s3")]
        self.assertIn("D16 every accepted ID is its own", failures(twice, done, ["/w/s0", "/w/s1"]))
        for name, launched in (("a launch nobody submitted", ["/w/s0", "/w/s1", "/w/s2"]),
                               ("a completed drone without a launch", ["/w/s0"])):
            with self.subTest(name=name):
                self.assertNotEqual(failures(sent, done, launched), [])
        self.module.failures.clear()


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
