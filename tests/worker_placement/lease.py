"""Offline process acceptance for one Remote_Only header and two enrolled peers."""
import base64
from contextlib import closing, contextmanager
import hashlib
import json
import os
from pathlib import Path
import secrets
import selectors
import shutil
import select
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir  # noqa: E402

LEASE_DOMAIN = b"noko-worker-lease/capability/v1"
READY_FRAME = 3
GO_FRAME = 4
RESULT_FRAME = 5
ACK_FRAME = 6
HEAD = b"%PDF-1.7\n"
ITEM = json.dumps([{"name": "fixture", "head": base64.b64encode(HEAD).decode()}]).encode()


def wait_for(check, what, seconds=8):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        found = check()
        if found:
            return found
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {what}")


def sha(data):
    return hashlib.sha256(data).digest()


def rows(root, database, sql):
    uri = (root / database).as_uri() + "?mode=ro"
    try:
        with closing(sqlite3.connect(uri, uri=True, timeout=0.1)) as db:
            return db.execute(sql).fetchall()
    except sqlite3.OperationalError as exc:
        if getattr(exc, "sqlite_errorcode", None) in {sqlite3.SQLITE_BUSY, sqlite3.SQLITE_CANTOPEN}:
            return []
        if "no such table" in str(exc):
            return []
        raise


def tree(root):
    return {
        str(p.relative_to(root)): sha(p.read_bytes()) if p.is_file() else None
        for p in sorted(root.rglob("*"))
    }


def fork_watch(queue, child):
    queue.control([select.kevent(child.pid, filter=select.KQ_FILTER_PROC,
                                flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                fflags=select.KQ_NOTE_FORK | select.KQ_NOTE_EXIT)], 0, 0)


def forks(queue):
    found = []
    for _ in range(128):
        batch = queue.control(None, 32, 0)
        found.extend(e.ident for e in batch if e.fflags & select.KQ_NOTE_FORK)
        if len(batch) < 32:
            return found
    raise AssertionError("fork observation exceeded its event budget")


class Fixture:
    def __init__(self, exe, scratch):
        self.exe = str(exe)
        self.scratch = scratch
        self.image = sha(Path(exe).read_bytes())
        self.policy = sha(b"native limits fixture policy")
        self.realm = secrets.token_bytes(16)
        self.keys = [secrets.token_bytes(32) for _ in range(2)]
        self.read = secrets.token_bytes(32)
        self.operate = secrets.token_bytes(32)
        self.control, self.a, self.b = [scratch / name for name in ("control", "a", "b")]
        for root in (self.control, self.a, self.b):
            root.mkdir(mode=0o700)
        self.counter = 0
        self.procs = []
        self.events = select.kqueue()
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(4)
        self.port = self.listener.getsockname()[1]
        self.attempt_cap = 2
        self.charge_cap = 2

    def bootstrap(self, role, index=0, port=None):
        prefix = bytes([1, role]) + self.realm
        policy = struct.pack("!I", 7) + self.policy + self.image
        if role == 1:
            enrollments = b"".join(
                bytes([ord("a") + i]).ljust(32, b"\0") + key + b"\1"
                for i, key in enumerate(self.keys)
            )
            read = sha(LEASE_DOMAIN + self.realm + self.read)
            operate = sha(LEASE_DOMAIN + self.realm + self.operate)
            return prefix + enrollments + policy + bytes([1, self.attempt_cap, self.charge_cap, 3]) + read + b"\3" + operate
        if role == 2:
            identity = bytes([ord("a") + index]).ljust(32, b"\0")
            return prefix + identity + self.keys[index] + policy + struct.pack("!H", port or self.port)
        return prefix + (self.read if role == 3 else self.operate)

    def start(self, args, bootstrap, data=b"", listener=False):
        self.counter += 1
        home = self.scratch / f"home-{self.counter}"
        home.mkdir(mode=0o700)
        env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(home),
               "TMP": str(home), "TEMP": str(home)}
        r, w = os.pipe()
        net = self.listener.fileno() if listener else -1
        passed = (r, net) if listener else (r,)
        command = [sys.executable, "-B", str(HERE / "lease.py"), "--exec", str(r), str(net),
                   self.exe, "worker", *map(str, args)]
        try:
            # The fixture owns every session through finish(). Separate
            # sessions keep Darwin from auto-continuing A's stopped child
            # when A dies and the old process group becomes orphaned.
            child = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, cwd=home, env=env,
                                     start_new_session=True, pass_fds=passed)
            self.procs.append(child)
            fork_watch(self.events, child)
            if bootstrap is not None:
                record = struct.pack("!I", len(bootstrap)) + bootstrap
                assert os.write(w, record) == len(record)
            child.stdin.write(data)
            child.stdin.close()
            child.stdin = None
        finally:
            os.close(r)
            os.close(w)
        return child

    def controller(self):
        return self.start(["resume", "--root", self.control, "--controller"], self.bootstrap(1), listener=True)

    def peer(self, index, port=None):
        identity = "ab"[index]
        root = (self.a, self.b)[index]
        return self.start(["resume", "--root", root, "--peer", identity, "--allow-native"],
                          self.bootstrap(2, index, port))

    def client(self, op, *args, data=b"", bootstrap=None, expected=0):
        role = 3 if op == "inspect" else 4
        deadline = time.monotonic() + 2
        while True:
            child = self.start([op, "--root", self.control, *args],
                               self.bootstrap(role) if bootstrap is None else bootstrap, data)
            out, err = child.communicate(timeout=12)
            record = json.loads(out) if out else None
            if (record and record.get("reason") == "busy-or-recovery-required"
                    and time.monotonic() < deadline):
                time.sleep(0.02)
                continue
            return self.check_result(child, expected, out, err)

    @staticmethod
    def check_result(child, expected, out, err):
        if child.returncode != expected or err:
            raise AssertionError((child.pid, child.returncode, expected, out, err))
        return json.loads(out)

    @staticmethod
    def result(child, expected=0):
        out, err = child.communicate(timeout=12)
        return Fixture.check_result(child, expected, out, err)

    def view(self, identity):
        return self.client("inspect", "--peer", identity)

    def connected(self, identity):
        def check():
            for child in self.procs[:3]:
                if child.poll() is not None:
                    raise AssertionError(("daemon exited before registration", child.communicate()))
            try:
                view = self.view(identity)
                return view if view["liveness"] == "connected" else None
            except AssertionError as exc:
                if "busy-or-recovery-required" in str(exc):
                    return None
                raise
        return wait_for(check, f"peer {identity} to connect")

    def finish(self):
        self.listener.close()
        for child in self.procs:
            try:
                os.killpg(child.pid, signal.SIGCONT)
                os.killpg(child.pid, signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                pass
        for child in self.procs:
            try:
                child.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                child.communicate(timeout=3)
        self.events.close()


@contextmanager
def fixture(exe, scratch):
    session = Fixture(exe, scratch)
    try:
        yield session
    except BaseException:
        for root, db, query in (
            (session.control, "control.db", "SELECT state FROM request"),
            (session.control, "control.db", "SELECT phase FROM dispatch"),
            (session.control, "control.db", "SELECT attempt,charge,released FROM attempt"),
            (session.control, "control.db", "SELECT * FROM outbox"),
            (session.a, "peer.db", "SELECT generation,phase FROM custody"),
            (session.b, "peer.db", "SELECT generation,phase FROM custody"),
        ):
            print(root.name, query, rows(root, db, query), flush=True)
        for child in session.procs[:3]:
            if child.poll() is not None:
                print("fixture exit", child.returncode, child.communicate(), flush=True)
        raise
    finally:
        session.finish()


def calibrate(cwd):
    with closing(select.kqueue()) as queue:
        env = {"PATH": "/usr/bin:/bin", "HOME": str(cwd)}
        with subprocess.Popen([sys.executable, "-c",
                               "import os; input(); p=os.fork(); os._exit(0) if p==0 else os.waitpid(p,0)"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=env, cwd=cwd) as child:
            fork_watch(queue, child)
            child.communicate(b"go\n", timeout=5)
            assert child.returncode == 0
            assert forks(queue) == [child.pid], "EVFILT_PROC NOTE_FORK calibration failed"


def verify_inspect_refusals(f):
    args = ["inspect", "--peer", "a"]
    snapshot = f.scratch / "inspect-refusals"
    snapshot.mkdir(mode=0o700)
    root_args = [*args, "--root", snapshot]
    boot = f.bootstrap(3)
    assert f.result(f.start(root_args, boot), 2)["reason"] == "missing"
    assert tree(snapshot) == {}
    db = snapshot / "control.db"
    db.write_bytes(b"not a database")
    db.chmod(0o600)
    before = tree(snapshot)
    assert f.result(f.start(root_args, boot), 2)["reason"] == "corrupt"
    assert tree(snapshot) == before
    shutil.copyfile(f.control / "control.db", db)
    with closing(sqlite3.connect(db)) as connection:
        connection.execute("UPDATE control SET version=2")
        connection.commit()
    before = tree(snapshot)
    assert f.result(f.start(root_args, boot), 2)["reason"] == "unsupported-version"
    assert tree(snapshot) == before
    # An exclusive transaction makes a consistent snapshot impossible.
    with closing(sqlite3.connect(db)) as connection:
        # Reading the same inode in this process would release SQLite's
        # process-wide POSIX advisory locks when that read handle closes.
        connection.execute("BEGIN EXCLUSIVE")
        busy = f.result(f.start(root_args, boot), 2)
        assert busy["reason"] == "busy-or-recovery-required", busy
        connection.rollback()
    assert tree(snapshot) == before


def verify_enrollment_refusals(f):
    fresh = f.scratch / "bad-enrollment"
    fresh.mkdir(mode=0o700)
    bad = bytearray(f.bootstrap(1))
    bad[83:115] = bad[18:50]  # duplicate the first fixed-width ID
    ctl = f.start(["resume", "--root", fresh, "--controller"], bad, listener=True)
    assert f.result(ctl, 2)["reason"] == "denied"
    assert tree(fresh) == {}
    for alias in (f.read, f.keys[0]):
        invalid_grants = bytearray(f.bootstrap(1))
        invalid_grants[-32:] = sha(LEASE_DOMAIN + f.realm + alias)
        ctl = f.start(["resume", "--root", fresh, "--controller"], invalid_grants, listener=True)
        assert f.result(ctl, 2)["reason"] == "denied"
        assert tree(fresh) == {}
    bad_peer = bytearray(f.bootstrap(2))
    bad_peer[-3] ^= 1  # last image byte, before the two-byte port
    peer = f.start(["resume", "--root", fresh, "--peer", "a", "--allow-native"], bad_peer)
    assert f.result(peer, 2)["reason"] == "denied"
    assert tree(fresh) == {}


def worker_lease_view(exe, work):
    with fixture(exe, work) as f:
        ctl = f.controller()
        def control_ready():
            if ctl.poll() is not None:
                raise AssertionError(("controller exited before initialization", ctl.returncode, ctl.communicate()))
            return rows(f.control, "control.db", "SELECT epoch FROM control")
        wait_for(control_ready, "controller schema")
        a, b = f.peer(0), f.peer(1)
        assert f.connected("a")["lease"] is None
        assert f.connected("b")["lease"] is None
        assert f.client("inspect", "--peer", "absent", bootstrap=f.bootstrap(4), expected=2)["reason"] == "denied"
        assert f.client("inspect", "--peer", "absent", expected=2)["reason"] == "unknown-peer"
        assert f.client("inspect", "--peer", "a", bootstrap=b"", expected=2)["reason"] == "denied"
        assert f.client("inspect", "--peer", "a", bootstrap=bytes([1, 3]) + f.realm + f.keys[0],
                        expected=2)["reason"] == "denied"
        assert f.client("classify", "--remote-only", "absent", "--isolation", "container",
                        "--allow-native", bootstrap=f.bootstrap(3), expected=2)["reason"] == "denied"
        assert f.client("inspect", "--peer", "a", "--peer", "b", expected=2)["reason"] == "usage"
        assert f.client("classify", "--remote-only", "a", "--isolation", "container",
                        "--allow-native", expected=2)["reason"] == "unsupported-isolation"
        assert f.client("classify", "--remote-only", "a", "--isolation", "native",
                        expected=2)["reason"] == "missing-native-authorization"

        for child in (ctl, a, b):
            child.send_signal(signal.SIGSTOP)
        try:
            before = tree(work / "control")
            first, second = f.view("a"), f.view("b")
            assert first["peer"] == "a" and second["peer"] == "b"
            assert first["capacity"] == second["capacity"] == 1
            assert first["occupied"] == second["occupied"] == 0
            assert tree(work / "control") == before
            verify_inspect_refusals(f)
            verify_enrollment_refusals(f)
        finally:
            for child in (ctl, a, b):
                child.send_signal(signal.SIGCONT)

        f.connected("a")
        f.connected("b")
        first = f.client("classify", "--remote-only", "a", "--isolation", "native", "--allow-native", data=ITEM)
        assert first["owner"] == "a" and first["format"] == "Pdf" and first["failure"] == "None", first
        assert first["attempt"] == first["charges"] == first["publication_count"] == 1, first
        assert first["sha256"] == sha(b"format=Pdf failure=None").hex()
        assert f.client("classify", "--remote-only", "a", "--isolation", "native", "--allow-native", data=ITEM) == first
        assert f.client("classify", "--remote-only", "b", "--isolation", "native",
                        "--allow-native", data=ITEM, expected=2)["reason"] == "conflict"
        wait_for(lambda: rows(f.control, "control.db", "SELECT released FROM attempt") == [(1,)], "verified release")
        assert rows(f.control, "control.db", "SELECT charge,released FROM attempt") == [(1, 1)]
        assert rows(f.control, "control.db", "SELECT bytes FROM receipt") == [(b"format=Pdf failure=None",)]
        assert rows(f.a, "peer.db", "SELECT generation,phase FROM custody") == [(1, 4)]
        assert rows(f.b, "peer.db", "SELECT generation FROM custody") == []
        assert (f.a / "execution" / "in-1-1" / "input").read_bytes() == HEAD
        assert forks(f.events) == [a.pid], "only selected peer A may have forked"
        assert f.view("a")["lease"]["phase"] == "done"
        assert f.view("b")["lease"] is None
        f.client("cancel", "--remote-only", "a")
        assert f.client("classify", "--remote-only", "a", "--isolation", "native", "--allow-native", data=ITEM) == first
        for index, child in enumerate((a, b)):
            who = "ab"[index]
            f.client("cancel", "--stop-peer", who)
            f.result(child)
            assert f.view(who)["liveness"] == "stopped"
        ctl.send_signal(signal.SIGTERM)
        f.result(ctl)
    print("worker_lease_view passed", flush=True)


class Relay:
    """Bounded one-link loopback relay owned and joined by the fixture."""
    def __init__(self, target):
        self.target = target
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(2)
        self.listener.setblocking(False)
        self.port = self.listener.getsockname()[1]
        self.closed = threading.Event()
        self.partition = threading.Event()
        self.hold_result = threading.Event()
        self.hold_ready = threading.Event()
        self.hold_go = threading.Event()
        self.hold_ack = threading.Event()
        self.captured = threading.Event()
        self.replay_old = threading.Event()
        self.injected = threading.Event()
        self.fresh_result = threading.Event()
        self.saved_result = b""
        self.error = None
        self.thread = threading.Thread(target=self.run, name="owned-loopback-relay")

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exception):
        self.closed.set()
        self.thread.join(timeout=4)
        self.listener.close()
        assert not self.thread.is_alive(), "relay did not exit"
        if self.error is not None:
            raise self.error

    def run(self):
        pair = []
        with selectors.DefaultSelector() as mux:
            mux.register(self.listener, selectors.EVENT_READ)
            bufs = [bytearray(), bytearray()]
            handshakes = (1, 2)
            counts = [0, 0]
            held = [False, False]

            def disconnect():
                for endpoint in pair:
                    mux.unregister(endpoint)
                    endpoint.close()
                pair.clear()
                for buffer in bufs:
                    buffer.clear()
                counts[:] = [0, 0]
                held[:] = [False, False]

            try:
                while not self.closed.is_set():
                    if self.partition.is_set() and pair:
                        disconnect()
                    for key, _ in mux.select(timeout=0.02):
                        if key.fileobj == self.listener:
                            incoming, _ = self.listener.accept()
                            if self.partition.is_set() or pair:
                                incoming.close()
                                continue
                            try:
                                remote = socket.create_connection(("127.0.0.1", self.target), timeout=0.25)
                            except OSError:
                                incoming.close()
                                continue
                            incoming.settimeout(0.25)
                            pair.extend((incoming, remote))
                            for side, endpoint in enumerate(pair):
                                mux.register(endpoint, selectors.EVENT_READ, side)
                            continue
                        if key.fileobj not in pair:
                            continue
                        side = key.data
                        try:
                            chunk = pair[side].recv(16 * 1024 + 4)
                            if not chunk:
                                disconnect()
                                continue
                            buffer = bufs[side]
                            buffer.extend(chunk)
                            while len(buffer) >= 4:
                                size = int.from_bytes(buffer[:4], "big")
                                if not 1 <= size <= 16 * 1024:
                                    raise AssertionError("relay got an invalid length")
                                if len(buffer) < size + 4:
                                    break
                                frame = bytes(buffer[:size + 4])
                                del buffer[:size + 4]
                                counts[side] += 1
                                established = counts[side] > handshakes[side]
                                if established and side == 0 and self.replay_old.is_set() and not self.injected.is_set():
                                    pair[1].sendall(self.saved_result)
                                    self.injected.set()
                                    held[0] = True
                                if established and side == 0 and frame[6] == READY_FRAME and self.hold_ready.is_set():
                                    self.captured.set()
                                    held[0] = True
                                if established and side == 0 and frame[6] == RESULT_FRAME:
                                    if self.hold_result.is_set():
                                        if not self.captured.is_set():
                                            self.saved_result = frame
                                            self.captured.set()
                                        held[0] = True
                                    elif frame != self.saved_result:
                                        self.fresh_result.set()
                                if established and side == 1 and frame[6] == GO_FRAME and self.hold_go.is_set():
                                    self.captured.set()
                                    held[1] = True
                                if established and side == 1 and frame[6] == ACK_FRAME and self.hold_ack.is_set():
                                    self.captured.set()
                                    held[1] = True
                                if not held[side]:
                                    pair[1 - side].sendall(frame)
                        except (ConnectionError, TimeoutError):
                            disconnect()
            except BaseException as exc:
                self.error = exc
            finally:
                disconnect()


def begin_fixture(f):
    ctl = f.controller()

    def initialized():
        if ctl.poll() is not None:
            raise AssertionError(("controller exited before initialization", ctl.returncode, ctl.communicate()))
        return rows(f.control, "control.db", "SELECT epoch FROM control")

    wait_for(initialized, "controller schema")
    return ctl


def inspect_until(f, who, predicate):
    def check():
        try:
            view = f.view(who)
            return view if predicate(view) else None
        except AssertionError as exc:
            if "busy-or-recovery-required" in str(exc):
                return None
            raise
    return wait_for(check, f"view of {who}")


def lease_loss_no_fallback(exe, work):
    with fixture(exe, work) as f, Relay(f.port) as relay:
        ctl = begin_fixture(f)
        relay.hold_result.set()
        a, b = f.peer(0, relay.port), f.peer(1)
        f.connected("a")
        f.connected("b")
        job = f.start(["classify", "--root", f.control, "--remote-only", "a",
                       "--isolation", "native", "--allow-native"], f.bootstrap(4), ITEM)
        assert relay.captured.wait(5), "A never emitted its charged result"
        assert rows(f.a, "peer.db", "SELECT code,bytes FROM result_outbox") == [(1280, b"format=Pdf failure=None")]
        active = inspect_until(f, "a", lambda v: v["lease"] and v["lease"]["phase"] == "charged")
        assert active["lease"]["charges"] == 1 and active["lease"]["publication_count"] == 0
        assert f.view("b")["lease"] is None
        relay.partition.set()
        detached = inspect_until(f, "a", lambda v: v["liveness"] == "disconnected")
        assert not detached["lease"]["expired"] and detached["occupied"] == 1
        expired = inspect_until(f, "a", lambda v: v["lease"]["expired"] and v["lease"]["phase"] == "lost")
        assert expired["occupied"] == 1 and expired["lease"]["stop_pending"]
        assert f.result(job, 1)["outcome"] == "blocked"
        ctl.kill()
        assert ctl.wait(timeout=3) == -signal.SIGKILL
        next_ctl = f.controller()
        takeover = inspect_until(f, "b", lambda v: v["controller_epoch"] == 2 and v["liveness"] == "connected")
        assert takeover["lease"] is None
        assert f.client("resume", "--remote-only", "b", "--isolation", "native", "--allow-native",
                        expected=2)["reason"] == "capacity"
        assert rows(f.control, "control.db", "SELECT charge,released FROM attempt") == [(1, 0)]
        assert rows(f.control, "control.db", "SELECT bytes FROM receipt") == []
        assert rows(f.b, "peer.db", "SELECT generation FROM custody") == []
        assert forks(f.events) == [a.pid], "B, controller or client forked before verified stop"
        relay.hold_result.clear()
        relay.replay_old.set()
        relay.partition.clear()
        assert relay.injected.wait(5), "old-session frame was never sent to epoch two"
        assert relay.fresh_result.wait(5), "A did not replay its logical result under a new session"
        wait_for(lambda: rows(f.control, "control.db", "SELECT released FROM attempt") == [(1,)], "A stop proof")
        wait_for(lambda: rows(f.a, "peer.db", "SELECT disposed,acknowledged FROM result_outbox") ==
                 [(1, 0)], "durable fenced disposition for A")
        assert rows(f.control, "control.db", "SELECT bytes FROM receipt") == []
        result = f.client("resume", "--remote-only", "b", "--isolation", "native", "--allow-native")
        assert result["owner"] == "b" and result["format"] == "Pdf"
        assert (result["attempt"], result["charges"], result["publication_count"]) == (2, 2, 1)
        wait_for(lambda: rows(f.control, "control.db", "SELECT charge,released FROM attempt ORDER BY attempt") ==
                 [(1, 1), (1, 1)], "both custody releases")
        assert rows(f.control, "control.db", "SELECT bytes FROM receipt") == [(b"format=Pdf failure=None",)]
        seen = forks(f.events)
        assert seen == [b.pid], ("only successor B may have forked", seen, b.pid)
        assert f.view("a")["lease"]["owner"] == "a"
        assert f.view("b")["lease"]["owner"] == "b"
        next_ctl.send_signal(signal.SIGTERM)
        f.result(next_ctl)
        final_ctl = f.controller()
        final = inspect_until(f, "b", lambda v: v["controller_epoch"] == 3)
        assert final["lease"]["charges"] == 2 and final["lease"]["publication_count"] == 1
        assert rows(f.control, "control.db", "SELECT bytes FROM receipt") == [(b"format=Pdf failure=None",)]
        final_ctl.send_signal(signal.SIGTERM)
        f.result(final_ctl)
    print("lease_loss_no_fallback passed", flush=True)


def lease_lost_ack(exe, work):
    with fixture(exe, work) as f, Relay(f.port) as relay:
        ctl = begin_fixture(f)
        relay.hold_ack.set()
        a, _ = f.peer(0, relay.port), f.peer(1)
        f.connected("a")
        result = f.client("classify", "--remote-only", "a", "--isolation", "native", "--allow-native", data=ITEM)
        assert relay.captured.wait(5), "controller did not send the committed ACK"
        assert rows(f.a, "peer.db", "SELECT disposed FROM result_outbox") == [(0,)]
        assert forks(f.events) == [a.pid]
        relay.partition.set()
        ctl.kill()
        assert ctl.wait(timeout=3) == -signal.SIGKILL
        a.send_signal(signal.SIGTERM)
        f.result(a, 1)
        restored = f.controller()
        again = f.peer(0, relay.port)
        relay.hold_ack.clear()
        relay.partition.clear()
        wait_for(lambda: rows(f.a, "peer.db", "SELECT disposed,acknowledged FROM result_outbox") == [(1, 1)],
                 "durable receipt acknowledgement")
        wait_for(lambda: rows(f.control, "control.db", "SELECT released FROM attempt") == [(1,)], "verified stop after ACK")
        receipt = f.client("classify", "--remote-only", "a", "--isolation", "native", "--allow-native", data=ITEM)
        assert receipt == result
        assert rows(f.control, "control.db", "SELECT charge,released FROM attempt") == [(1, 1)]
        assert rows(f.control, "control.db", "SELECT * FROM outbox") == []
        assert forks(f.events) == [], "restart re-executed a consumed attempt"
        f.client("cancel", "--stop-peer", "a")
        f.result(again)
        restored.send_signal(signal.SIGTERM)
        f.result(restored)
    print("lease_lost_ack passed", flush=True)


def lease_cancel_before_and_after_charge(exe, work):
    for charged in (False, True):
        root = work / ("after-charge" if charged else "before-ready")
        root.mkdir(mode=0o700)
        with fixture(exe, root) as f, Relay(f.port) as relay:
            ctl = begin_fixture(f)
            gate = relay.hold_result if charged else relay.hold_ready
            gate.set()
            a = f.peer(0, relay.port)
            f.peer(1)
            f.connected("a")
            f.connected("b")
            submit = f.start(["classify", "--root", f.control, "--remote-only", "a",
                              "--isolation", "native", "--allow-native"], f.bootstrap(4), ITEM)
            assert relay.captured.wait(5), ("missing cancel barrier", charged)
            assert rows(f.control, "control.db", "SELECT charge FROM attempt") == [(int(charged),)]
            f.client("cancel", "--remote-only", "a")
            f.client("cancel", "--remote-only", "a")
            assert f.result(submit, 1)["outcome"] == "cancelled"
            relay.partition.set()
            inspect_until(f, "a", lambda v: v["liveness"] == "disconnected")
            gate.clear()
            relay.partition.clear()
            wait_for(lambda: rows(f.control, "control.db", "SELECT charge,released FROM attempt") ==
                     [(int(charged), 1)], "stop after cancellation")
            view = f.view("a")
            assert view["lease"]["phase"] == "cancelled" and view["lease"]["publication_count"] == 0
            assert rows(f.control, "control.db", "SELECT bytes FROM receipt") == []
            assert forks(f.events) == ([a.pid] if charged else []), "unexpected fork after cancellation"
            ctl.send_signal(signal.SIGTERM)
            f.result(ctl)
    print("lease_cancel_before_and_after_charge passed", flush=True)


def peer_child_pid(f, parent):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(f.scratch),
           "TMPDIR": str(f.scratch), "TMP": str(f.scratch), "TEMP": str(f.scratch)}
    result = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,pgid="], check=True, capture_output=True,
                            text=True, timeout=2, env=env, cwd=f.scratch)
    children = [int(pid) for pid, ppid, pgid in (line.split() for line in result.stdout.splitlines())
                if int(ppid) == parent and int(pgid) == parent]
    assert len(children) <= 1, ("multiple children in peer group", parent, children)
    return children[0] if children else None


def lease_peer_crash_before_consumption(exe, work):
    with fixture(exe, work) as f, Relay(f.port) as relay:
        ctl = begin_fixture(f)
        relay.hold_go.set()
        a, b = f.peer(0, relay.port), f.peer(1)
        f.connected("a")
        f.connected("b")
        submit = f.start(["classify", "--root", f.control, "--remote-only", "a", "--isolation", "native",
                          "--allow-native"], f.bootstrap(4), ITEM)
        assert relay.captured.wait(5), "the charged Go never reached the relay"
        assert rows(f.control, "control.db", "SELECT charge,released FROM attempt") == [(1, 0)]
        assert rows(f.a, "peer.db", "SELECT phase FROM custody") == [(1,)]
        assert forks(f.events) == [], "peer launched before receiving Go"
        relay.partition.set()
        a.kill()
        ctl.kill()
        assert a.wait(timeout=3) == ctl.wait(timeout=3) == -signal.SIGKILL
        next_ctl = f.controller()
        inspect_until(f, "b", lambda v: v["controller_epoch"] == 2 and v["liveness"] == "connected")
        f.result(submit, 1)
        assert f.client("resume", "--remote-only", "b", "--isolation", "native", "--allow-native",
                        expected=2)["reason"] == "capacity"

        restored = f.peer(0, relay.port)
        relay.hold_go.clear()
        relay.partition.clear()
        wait_for(lambda: rows(f.control, "control.db", "SELECT charge,released FROM attempt") ==
                 [(1, 1)], "verified stop before Go")
        assert rows(f.a, "peer.db", "SELECT phase FROM custody") == [(4,)]
        assert rows(f.a, "peer.db", "SELECT bytes FROM result_outbox") == []
        assert forks(f.events) == [], "recovery launched a fenced Go"
        result = f.client("resume", "--remote-only", "b", "--isolation", "native", "--allow-native")
        assert (result["owner"], result["charges"], result["publication_count"]) == ("b", 2, 1)
        assert forks(f.events) == [b.pid], "only the new attempt may launch"
        f.client("cancel", "--stop-peer", "a")
        f.result(restored)
        next_ctl.send_signal(signal.SIGTERM)
        f.result(next_ctl)
    print("lease_peer_crash_before_consumption passed", flush=True)


def lease_peer_crash_lock_exclusion(exe, work):
    with fixture(exe, work) as f, Relay(f.port) as relay:
        ctl = begin_fixture(f)
        relay.hold_result.set()
        a, b = f.peer(0, relay.port), f.peer(1)
        f.connected("a")
        f.connected("b")
        submit = f.start(["classify", "--root", f.control, "--remote-only", "a", "--isolation", "native",
                          "--allow-native"], f.bootstrap(4), ITEM)
        assert relay.captured.wait(5), "no result from the constrained peer child"
        pid = wait_for(lambda: peer_child_pid(f, a.pid), "child of selected peer")
        assert forks(f.events) == [a.pid]
        os.kill(pid, signal.SIGSTOP)
        try:
            relay.partition.set()
            a.kill()
            assert a.wait(timeout=3) == -signal.SIGKILL
            expired = inspect_until(f, "a", lambda v: v["lease"]["expired"] and v["lease"]["phase"] == "lost")
            assert expired["occupied"] == 1
            assert f.result(submit, 1)["outcome"] == "blocked"
            relay.hold_result.clear()
            restored = f.peer(0, relay.port)
            relay.partition.clear()
            inspect_until(f, "a", lambda v: v["liveness"] == "connected")
            assert f.client("resume", "--remote-only", "b", "--isolation", "native", "--allow-native",
                            expected=2)["reason"] == "capacity"
            assert rows(f.control, "control.db", "SELECT released FROM attempt") == [(0,)]
            assert rows(f.a, "peer.db", "SELECT phase FROM custody") == [(3,)]
        finally:
            try:
                os.kill(pid, signal.SIGCONT)
            except ProcessLookupError:
                pass
        wait_for(lambda: rows(f.control, "control.db", "SELECT released FROM attempt") == [(1,)], "original lock release")
        assert rows(f.control, "control.db", "SELECT bytes FROM receipt") == []
        result = f.client("resume", "--remote-only", "b", "--isolation", "native", "--allow-native")
        assert result["owner"] == "b" and result["charges"] == 2
        assert forks(f.events) == [b.pid], "same-root recovery respawned an old attempt"
        f.client("cancel", "--stop-peer", "a")
        f.result(restored)
        ctl.send_signal(signal.SIGTERM)
        f.result(ctl)
    print("lease_peer_crash_lock_exclusion passed", flush=True)


def lease_corrupt_staging_stays_unlaunched(exe, work):
    with fixture(exe, work) as f:
        f.attempt_cap = 1
        ctl = begin_fixture(f)
        # An incomplete, unauthenticated frame must not tie up admission or
        # populate a peer row. The fixture owns and closes this socket.
        with socket.create_connection(("127.0.0.1", f.port), timeout=1) as bad:
            bad.sendall(struct.pack("!I", 204) + b"\x01")
        f.peer(0)
        f.peer(1)
        f.connected("a")
        f.connected("b")
        staging = f.a / "execution" / "in-1-1"
        staging.mkdir(mode=0o700)
        poisoned = staging / "input"
        payload = b"%PDF-9.9\n"
        poisoned.write_bytes(payload)
        poisoned.chmod(0o600)
        result = f.client("classify", "--remote-only", "a", "--isolation", "native",
                          "--allow-native", data=ITEM, expected=1)
        assert result["outcome"] == "blocked"
        wait_for(lambda: rows(f.control, "control.db", "SELECT charge,released FROM attempt") ==
                 [(0, 1)], "no-start tombstone after corrupt transfer")
        assert rows(f.a, "peer.db", "SELECT phase,inode FROM custody") == [(4, 0)]
        assert rows(f.control, "control.db", "SELECT bytes FROM receipt") == []
        assert poisoned.read_bytes() == payload
        assert f.view("a")["lease"]["phase"] == "exhausted"
        assert f.client("resume", "--remote-only", "b", "--isolation", "native", "--allow-native",
                        expected=2)["reason"] == "budget"
        assert forks(f.events) == [], "corrupt staged bytes triggered a launch"
        ctl.send_signal(signal.SIGTERM)
        f.result(ctl)
    print("lease_corrupt_staging_stays_unlaunched passed", flush=True)


def run(exe, scratch=None):
    with tempfile.TemporaryDirectory(prefix="run.", dir=scratch or build_dir(ROOT)) as name:
        work = Path(name)
        calibrate(work)
        for exercise in (worker_lease_view, lease_loss_no_fallback, lease_lost_ack,
                         lease_cancel_before_and_after_charge, lease_peer_crash_before_consumption, lease_peer_crash_lock_exclusion,
                         lease_corrupt_staging_stays_unlaunched):
            session = work / exercise.__name__
            session.mkdir(mode=0o700)
            exercise(exe, session)


def owned_exec(args):
    boot, network = map(int, args[:2])
    # Copy both sources to high descriptors before replacing either target.
    import fcntl
    keep_boot = fcntl.fcntl(boot, fcntl.F_DUPFD_CLOEXEC, 100)
    keep_net = fcntl.fcntl(network, fcntl.F_DUPFD_CLOEXEC, 100) if network >= 0 else -1
    os.close(boot)
    if network >= 0:
        os.close(network)
    os.dup2(keep_boot, 3)
    if keep_net >= 0:
        os.dup2(keep_net, 4)
    os.execv(args[2], args[2:])


if __name__ == "__main__":
    if sys.argv[1] == "--exec":
        owned_exec(sys.argv[2:])
    else:
        run(Path(sys.argv[1]).resolve())
