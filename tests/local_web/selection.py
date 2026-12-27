"""Exercise profile selection through the real Darwin client and offline services."""
import concurrent.futures
import contextlib
import hashlib
import hmac
import http.client
import http.server
import json
import os
from pathlib import Path
from contextlib import closing
import re
import secrets
import select
import shutil
import sqlite3
import subprocess
import sys
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "device_approve"))
import journey as device_flow

QUERY = "{ sessionStatus { sessionId revision terminal { cause } } }"
GENERATION = "2"
RUN_ID = "7"
ERROR = b"noko serve: error: "
BOUND = 20


def check(condition, label):
    if not condition:
        raise AssertionError(label)


def safe_error(data):
    known = {
        b"invalid client arguments", b"malformed credential reference", b"missing credential",
        b"unenrolled service binding", b"stale service selection", b"missing saved service name",
        b"no saved service selected", b"service read denied", b"unsafe client profile state",
        b"service transport unavailable", b"client profile conflict", b"writing the result failed",
    }
    for message in known:
        if data == ERROR + message + b"\n":
            return message.decode()
    return f"{len(data)} bytes"


def exact(result, label, expected=None, error=None, code=1):
    if error is not None:
        check((result.returncode, result.stdout, result.stderr) ==
              (code, b"", ERROR + error.encode() + b"\n"),
              f"{label}: exit {result.returncode}, stdout {len(result.stdout)}, stderr {safe_error(result.stderr)}")
        return
    encoded = (json.dumps(expected, separators=(",", ":")) + "\n").encode()
    check((result.returncode, result.stdout, result.stderr) == (0, encoded, b""),
          f"{label}: exit {result.returncode}, stdout {len(result.stdout)}, stderr {safe_error(result.stderr)}")


def private_dir(parent, name):
    path = parent / name
    path.mkdir(mode=0o700)
    return path


class Journey:
    def __init__(self, fixture):
        self.fixture = fixture
        self.profile = private_dir(fixture.root, "service-client")
        self.credentials = private_dir(self.profile, "credentials")
        self.streams = []
        self.secrets = []

    def install_fallback(self, fallback):
        if fallback is None:
            return
        state = self.fixture.home / ".noko"
        state.mkdir(mode=0o700, exist_ok=True)
        record = state / "serve-web.json"
        record.write_text(json.dumps({"host": "127.0.0.1", "port": fallback.port}))
        record.chmod(0o600)
        probe = self.command("serve", "status")
        check((probe.returncode, probe.stdout, probe.stderr) == (0, b"ok\n", b"") and
              len(fallback.requests) == 1, "local fallback trap is live")
        fallback.requests.clear()
        local_runs = private_dir(private_dir(state, "nokoapp"), "runs")
        sentinel = local_runs / "sentinel"
        sentinel.write_bytes(b"local run custody")
        self.local_runs = local_runs

    def command(self, *args, frame=None):
        result = subprocess.run([self.fixture.binary, *map(str, args)], cwd=self.fixture.root,
                                env=self.fixture.env, input=frame or b"", capture_output=True, timeout=BOUND)
        self.streams.append((result.stdout, result.stderr))
        return result

    def client(self, verb, *args, frame=None, profile=None):
        return self.command("serve", "client", verb, "--profile-dir", profile or self.profile, *args, frame=frame)

    def device(self, auth, approve=True):
        pair = auth.start()
        self.secrets.extend(pair[k].encode() for k in ("deviceID", "deviceSecret"))
        if approve:
            result = self.fixture.auth("approve-device", "--", pair["deviceID"], "kim")
            check(result[0] == 0 and not result[2], "approve pair")
        return pair

    def enroll(self, runtime, auth, pair, user="kim", pid=None, auth_pid=None, direct=None, profile=None):
        frame = (pair["deviceID"] + "\n" + pair["deviceSecret"] + "\n").encode()
        result = self.client("enroll", *(direct or runtime.direct()), "--pid", pid or runtime.pid,
                             "--auth-origin", f"http://127.0.0.1:{auth.port}",
                             "--auth-pid", auth_pid or auth.process.pid, "--user", user, frame=frame, profile=profile)
        if result.returncode == 0:
            material = ((profile or self.profile) / ("session-" + runtime.reference)).read_bytes()
            self.secrets.append(material[:43])
        return result

    def no_leaks(self):
        for path in self.fixture.root.rglob("*"):
            if not path.is_file() or path.is_symlink():
                continue
            if (path.is_relative_to(self.credentials) or path.is_relative_to(self.fixture.devices) or
                    path.is_relative_to(self.fixture.accounts) or
                    (path.parent == self.profile and path.name.startswith("session-"))):
                continue
            data = path.read_bytes()
            check(all(secret not in data for secret in self.secrets), "synthetic secret in fixture artifact")
        check(all(secret not in data for pair in self.streams for data in pair for secret in self.secrets),
              "synthetic secret in process stream")
        if hasattr(self, "local_runs"):
            sentinel = self.local_runs / "sentinel"
            check(list(self.local_runs.iterdir()) == [sentinel] and sentinel.read_bytes() == b"local run custody",
                  "local run store changed")


class Runtime:
    def __init__(self, journey, label, steps):
        self.journey = journey
        root = private_dir(journey.fixture.root, label)
        self.store = private_dir(root, "runs")
        self.keys = private_dir(root, "keys")
        self.instance = secrets.token_hex(16)
        source = root / "workflow.json"
        source.write_text(json.dumps({
            "format": "noko-local-v1", "id": "demo", "entryStepId": "s0",
            "nodes": [{"id": "n", "kind": "literal", "text": "synthetic"}],
            "steps": [{"id": f"s{i}", "nodeId": "n"} for i in range(steps)],
            "transitions": [{"fromStepId": f"s{i}", "target": {"kind": "local", "toStepId": f"s{i+1}"}} for i in range(steps - 1)],
        }))
        result = journey.command("workflow", "run", "--store", self.store, "--run-id", RUN_ID, source)
        check(result.returncode == 0, f"create {label} run, exit {result.returncode}")
        result = journey.command("session", "status", RUN_ID, "--store", self.store, "--output", "json")
        check(result.returncode == 0 and not result.stderr, "independent session status")
        session = json.loads(result.stdout)["session"]
        self.facts = {"sessionId": session["sessionId"], "revision": session["revision"],
                      "terminal": {"cause": session["terminal"]["cause"]}}
        check(self.facts["sessionId"] == RUN_ID and self.facts["terminal"]["cause"] == "succeeded",
              "independent session completed")
        self.process = None
        self.generation = GENERATION
        self.issue(self.generation)
        self.start()

    def args(self, generation):
        return ["--keys", str(self.keys), "--instance", self.instance, "--generation", generation,
                "--scope", "session.status"]

    def issue(self, generation):
        self.reference = secrets.token_hex(16)
        self.delivery = self.journey.credentials / self.reference
        result = self.journey.command("service", "key", "issue", *self.args(generation),
                                      "--ttl", "300", "--out", self.delivery)
        check(result.returncode == 0 and not result.stderr and re.fullmatch(rb"[a-f0-9]{32}\n", result.stdout),
              "issue private delivery")
        self.key_id = result.stdout.decode().strip()
        self.token = self.delivery.read_bytes().strip()
        self.journey.secrets.append(self.token)

    def start(self):
        self.process, self.port = self.launch(self.generation)
        self.pid = self.process.pid

    def launch(self, generation):
        fixture = self.journey.fixture
        process = subprocess.Popen(
            [fixture.binary, "workflow", "serve", "--managed", "runtime", RUN_ID, "--store", str(self.store),
             *self.args(generation)], cwd=fixture.root, env=fixture.env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        try:
            check(select.select([process.stdout], [], [], BOUND)[0], "runtime did not announce")
            line = os.read(process.stdout.fileno(), 256)
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)/graphql\n", line)
            check(match is not None, "runtime announcement")
            return process, int(match[1])
        except BaseException:
            self.reap(process)
            raise

    def reap(self, process):
        if process.poll() is None:
            process.kill()
        self.journey.streams.append(process.communicate(timeout=BOUND))

    def close(self):
        if self.process is not None:
            self.reap(self.process)
            self.process = None

    def direct(self, port=None):
        return ("--endpoint", f"http://127.0.0.1:{port or self.port}/graphql", "--instance", self.instance,
                "--generation", self.generation, "--ref", self.reference, "--run-id", RUN_ID)

    def revoke(self):
        result = self.journey.command("service", "key", "revoke", "--keys", self.keys, "--id", self.key_id)
        check(result.returncode == 0, "revoke service grant")

    def managed(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=BOUND)
        try:
            connection.request("POST", "/graphql", json.dumps({"query": QUERY}),
                               {"Authorization": "Bearer " + self.token.decode(), "X-Noko-Generation": self.generation,
                                "Content-Type": "application/json"})
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()


def entry(runtime, name, revision, selected=False, port=None):
    return {"viewRevision": str(revision),
            "entry": {"name": name, "selected": selected, "endpoint": runtime.direct(port)[1],
                      "instance": runtime.instance, "generation": runtime.generation, "runId": RUN_ID}}


def status(runtime, name, revision):
    return {"instance": runtime.instance, "generation": runtime.generation, "viewRevision": str(revision),
            "name": name, "sessionStatus": runtime.facts}


def saved_service_selection(work, binary, fallback=None):
    fixture = device_flow.Fixture(work, binary)
    j = Journey(fixture)
    j.install_fallback(fallback)
    device_flow.invite(fixture, "kim")
    with contextlib.ExitStack() as ownership:
        auth = device_flow.Server(fixture)
        ownership.callback(auth.kill)
        a = Runtime(j, "runtime-a", 1)
        ownership.callback(a.close)
        b = Runtime(j, "runtime-b", 2)
        ownership.callback(b.close)
        check(a.facts != b.facts and a.managed() == (200, {"data": {"sessionStatus": a.facts}}) and
              b.managed() == (200, {"data": {"sessionStatus": b.facts}}), "two independent runtime oracles")
        exact(j.client("status", *a.direct()), "raw delivery cannot read", error="unenrolled service binding")
        exact(j.client("status", *a.direct()[:7], "../bad", *a.direct()[8:]), "malformed reference",
              error="malformed credential reference", code=2)
        exact(j.client("status", *a.direct()[:7], "a"*32, *a.direct()[8:]), "missing delivery",
              error="missing credential")
        for kind in ("wrong secret", "cancelled", "expired", "revoked", "wrong user"):
            probe = j.device(auth, approve=kind in ("wrong secret", "revoked", "wrong user"))
            username = "other" if kind == "wrong user" else "kim"
            if kind == "wrong secret":
                probe = dict(probe, deviceSecret="X"*43)
            if kind == "cancelled":
                check(auth.device("cancel", {k: probe[k] for k in ("deviceID", "deviceSecret")})[0] == 200,
                      "cancel pending pair")
            if kind == "expired":
                with closing(sqlite3.connect(fixture.devices / "device_auth.sqlite", timeout=5)) as db:
                    check(db.execute("UPDATE devices SET created_at_sec=created_at_sec-1000, expires_at_sec=created_at_sec-1 WHERE device_id=?",
                                     (probe["deviceID"],)).rowcount == 1, "expired fixture")
                    db.commit()
            if kind == "revoked":
                check(fixture.auth("revoke-device", "--", probe["deviceID"])[0] == 0, "revoke approved pair")
            exact(j.enroll(a, auth, probe, user=username), kind, error="service read denied")
            exact(j.client("list"), kind + " installed nothing", {"viewRevision": "0", "entries": []})
        pending = j.device(auth, approve=False)
        exact(j.enroll(a, auth, pending), "pending collection", error="service read denied")
        exact(j.client("list"), "pending installed nothing", {"viewRevision": "0", "entries": []})
        approved = j.device(auth)
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            start = threading.Barrier(2, timeout=BOUND)

            def enroll_once():
                start.wait()
                return j.enroll(a, auth, approved)

            futures = [pool.submit(enroll_once) for _ in range(2)]
            winner, loser = sorted((job.result(timeout=BOUND) for job in futures), key=lambda r: r.returncode)
        exact(winner, "first enrollment", entry(a, None, 1))
        check(loser.returncode == 1 and loser.stdout == b"" and
              loser.stderr in [ERROR + reason + b"\n" for reason in
                               (b"service read denied", b"stale service selection", b"client profile conflict")],
              "exactly one enrollment wins")
        check(fixture.listed()[approved["deviceID"]]["status"] == "used", "device used after collection")
        check(auth.poll(approved)[0] == 410, "collected device cannot be replayed")
        exact(j.client("status", *a.direct()), "direct before saving", status(a, None, 1))
        exact(j.client("save", "a", *a.direct()), "save A", entry(a, "a", 2))
        exact(j.client("list"), "list A", {"viewRevision": "2", "entries": [entry(a, "a", 2)["entry"]]})
        exact(j.client("show", "a"), "show A", entry(a, "a", 2))
        exact(j.client("status", "--selected"), "save does not select", error="no saved service selected")
        exact(j.client("use", "a"), "select A", entry(a, "a", 3, True))
        exact(j.client("status", "--remote", "a"), "read named A", status(a, "a", 3))
        exact(j.client("status", "--selected"), "reopen selected A", status(a, "a", 3))
        pair_b = j.device(auth)
        exact(j.enroll(b, auth, pair_b), "enroll B", entry(b, None, 4))
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            gate = threading.Barrier(2, timeout=BOUND)

            def save_b():
                gate.wait()
                return j.client("save", "b", *b.direct())

            saves = [pool.submit(save_b) for _ in range(2)]
            saved, conflict = sorted((future.result(timeout=BOUND) for future in saves), key=lambda r: r.returncode)
        exact(saved, "concurrent save B", entry(b, "b", 5))
        exact(conflict, "duplicate save", error="client profile conflict")
        exact(j.client("status", "--remote", "b"), "read B", status(b, "b", 5))
        exact(j.client("status", "--selected"), "named B leaves A selected", status(a, "a", 5))
        exact(j.client("use", "b"), "switch to B", entry(b, "b", 6, True))
        exact(j.client("status", "--selected"), "reopen selected B", status(b, "b", 6))
        exact(j.client("list"), "names sorted", {"viewRevision": "6", "entries":
              [entry(a, "a", 6)["entry"], entry(b, "b", 6, True)["entry"]]})
        storage_controls(j, a, b, 6)
        # Revoking the session alone leaves the service key valid.
        check(fixture.auth("revoke-device", "--", approved["deviceID"])[0] == 0, "revoke collected human session")
        exact(j.client("status", "--remote", "a"), "human authorization required", error="service read denied")
        check(a.managed() == (200, {"data": {"sessionStatus": a.facts}}), "human revoke does not revoke service key")
        exact(j.client("remove", "a"), "remove A", entry(a, "a", 7))
        exact(j.client("status", "--remote", "a"), "A gone after removal", error="missing saved service name")
        exact(j.client("status", *a.direct()), "direct A gone after removal", error="unenrolled service binding")
        exact(j.client("status", "--selected"), "B survives A removal", status(b, "b", 7))
        exact(j.client("remove", "b"), "remove selected B", entry(b, "b", 8))
        exact(j.client("status", "--selected"), "selection cleared", error="no saved service selected")
        restarted_runtime(j, auth, a, ownership, 8)
        if fallback is not None:
            check(not fallback.requests, "service selection dialed the local probe")
        j.no_leaks()


def storage_controls(j, a, b, revision):
    expected = status(b, "b", revision)
    direct = b.direct()
    request = ("status", *direct)
    raw = b.delivery.read_bytes()
    shutil.copyfile(a.delivery, b.delivery)
    exact(j.client(*request), "different key contents", error="stale service selection")
    b.delivery.write_bytes(raw)
    b.delivery.chmod(0o644)
    exact(j.client(*request), "loose delivery mode", error="unsafe client profile state")
    b.delivery.chmod(0o600)
    hidden = b.delivery.with_suffix(".held")
    b.delivery.rename(hidden)
    exact(j.client(*request), "missing delivered key", error="missing credential")
    b.delivery.symlink_to(hidden.name)
    exact(j.client(*request), "linked delivery", error="unsafe client profile state")
    b.delivery.unlink()
    os.link(hidden, b.delivery)
    exact(j.client(*request), "multi-link delivery", error="unsafe client profile state")
    b.delivery.unlink()
    hidden.rename(b.delivery)
    session = j.profile / ("session-" + b.reference)
    human = session.read_bytes()
    session.write_bytes(raw.ljust(len(human), b" "))
    exact(j.client(*request), "service key substituted for session", error="stale service selection")
    session.write_bytes(human)
    b.delivery.write_bytes(human[:43] + b"\n")
    exact(j.client(*request), "human session substituted for delivery", error="unsafe client profile state")
    b.delivery.write_bytes(raw)
    exact(j.client(*request), "restored original credentials", expected)
    copied = private_dir(j.fixture.root, "copied-profile")
    for name in ("client-index", "client-lock", "client-key"):
        shutil.copy2(j.profile / name, copied / name)
    exact(j.client("list", profile=copied), "copied index", error="unsafe client profile state")
    other = private_dir(j.fixture.root, "other-profile")
    exact(j.client("status", "--remote", "b", profile=other), "isolated profile", error="missing saved service name")
    alias = j.fixture.root / "profile-link"
    alias.symlink_to(j.profile)
    exact(j.client("list", profile=alias), "linked profile", error="unsafe client profile state")
    index_path = j.profile / "client-index"
    index = index_path.read_bytes()
    for altered in (index[:-1], index + b"x", b"?" + index[1:]):
        index_path.write_bytes(altered)
        exact(j.client("list"), "damaged index", error="unsafe client profile state")
    # Version 1 stores the revision after magic, directory ID, lock ID and incarnation.
    revision_offset = 8 + 32 + 32 + 16
    body = index[:revision_offset] + b"\xff"*8 + index[revision_offset+8:-32]
    key = (j.profile / "client-key").read_bytes()
    index_path.write_bytes(body + hmac.digest(key, body, hashlib.sha256))
    exact(j.client("use", "b"), "revision exhaustion", error="client profile conflict")
    index_path.write_bytes(index)
    exact(j.client("status", "--selected"), "index restored", expected)


class QuietPeer:
    """An owned listener in a different process, from a port used by a prior pin."""

    CHILD = """
import socket, sys
with socket.socket() as listener:
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(('127.0.0.1', int(sys.argv[1])))
    listener.listen(1)
    listener.settimeout(8)
    print(listener.getsockname()[1], flush=True)
    try:
        conn, _ = listener.accept()
    except TimeoutError:
        print(0, flush=True)
    else:
        with conn:
            conn.settimeout(6)
            print(len(conn.recv(4096)), flush=True)
"""

    def __init__(self, fixture, port):
        self.process = subprocess.Popen([sys.executable, "-B", "-c", self.CHILD, str(port)], env=fixture.env,
                                        cwd=fixture.root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE)
        try:
            check(select.select([self.process.stdout], [], [], BOUND)[0], "peer announcement")
            self.port = int(self.process.stdout.readline())
        except BaseException:
            self.close()
            raise

    def expect_no_bytes(self):
        out, err = self.process.communicate(timeout=BOUND)
        check(self.process.returncode == 0 and out == b"0\n" and err == b"", "replacement received credentials")

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.communicate(timeout=BOUND)


def restarted_runtime(j, auth, a, ownership, revision):
    a.issue(a.generation)
    old_port = a.port
    pair = j.device(auth)
    exact(j.enroll(a, auth, pair), "enroll before restart", entry(a, None, revision+1))
    exact(j.client("save", "restart", *a.direct()), "save before restart", entry(a, "restart", revision+2))
    old_entry = entry(a, "restart", revision+3)
    a.close()
    trap = QuietPeer(j.fixture, old_port)
    ownership.callback(trap.close)
    # The old pin has disappeared even though the exact address is open.
    exact(j.client("status", "--remote", "restart"), "replacement at old port", error="stale service selection")
    # Even a live same-UID process with the wrong accepted FD must not receive a key.
    a.issue(a.generation)
    fresh = j.device(auth)
    exact(j.enroll(a, auth, fresh, pid=auth.process.pid), "wrong pinned runtime PID", error="service transport unavailable")
    trap.expect_no_bytes()
    exact(j.client("remove", "restart"), "remove retired generation", old_entry)
    a.generation = "3"
    a.issue(a.generation)
    a.start()
    fresh = j.device(auth)
    exact(j.enroll(a, auth, fresh), "explicit new generation enrollment", entry(a, None, revision+4))
    exact(j.client("status", *a.direct()), "new generation direct read", status(a, None, revision+4))



def late_verdict(result, *, wanted_code, wanted_out, wanted_err, requests, expected_requests,
                 fallback, replay_code):
    check((result.returncode, result.stdout, result.stderr) == (wanted_code, wanted_out, wanted_err),
          "late read computed a different result")
    check(requests == expected_requests, "wrong count of managed authorizations")
    check(fallback == 0, "local fallback traffic")
    check(replay_code == 410, "device collection replay accepted")


class Relay:
    """One owned loopback relay with an event at the complete upstream reply."""

    def __init__(self, runtime):
        self.runtime = runtime
        self.ready, self.release = threading.Event(), threading.Event()
        self.release.set()
        self.requests = []
        self.failure = False
        self.hold = False
        self.override = None
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def setup(self):
                self.request.settimeout(BOUND)
                super().setup()

            def log_message(self, *_):
                pass

            def do_POST(self):
                self.close_connection = True
                try:
                    owner.request(self)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                except Exception:
                    owner.failure = True
                    owner.ready.set()

        class Server(http.server.HTTPServer):
            allow_reuse_address = True

            def handle_error(self, *_):
                owner.failure = True
                owner.ready.set()

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_port
        self.thread = threading.Thread(target=self.server.serve_forever)
        self.thread.start()

    def request(self, handler):
        runtime = self.runtime
        body = handler.rfile.read(int(handler.headers["Content-Length"]))
        check(handler.path == "/graphql" and handler.headers.get_all("Host") == [f"127.0.0.1:{self.port}"],
              "relay destination")
        check(handler.headers.get_all("Authorization") == ["Bearer " + runtime.token.decode()] and
              handler.headers.get_all("X-Noko-Generation") == [runtime.generation] and
              json.loads(body) == {"query": QUERY}, "relay request contract")
        conn = http.client.HTTPConnection("127.0.0.1", runtime.port, timeout=BOUND)
        try:
            conn.request("POST", "/graphql", body, {"Content-Type": "application/json",
                         "Authorization": handler.headers["Authorization"],
                         "X-Noko-Generation": handler.headers["X-Noko-Generation"]})
            response = conn.getresponse()
            replacement = self.override
            answer = response.read()
            self.requests.append(response.status)
            if self.hold:
                check(response.status == 200 and json.loads(answer) == {"data": {"sessionStatus": runtime.facts}},
                      "held upstream candidate")
                self.hold = False
                self.ready.set()
                check(self.release.wait(BOUND), "test did not release reply")
            if replacement is not None:
                if replacement:
                    handler.connection.sendall(replacement)
                return
            handler.send_response(response.status)
            handler.send_header("Content-Type", "application/json")
            handler.send_header("Content-Length", str(len(answer)))
            handler.send_header("Connection", "close")
            handler.end_headers()
            handler.wfile.write(answer)
        finally:
            conn.close()

    def arm(self):
        self.ready.clear()
        self.release.clear()
        self.hold = True
        return len(self.requests)

    def close(self):
        self.release.set()
        self.server.shutdown()
        self.thread.join(BOUND)
        self.server.server_close()
        check(not self.thread.is_alive() and not self.failure, "relay failed or remained live")


def revoked_generation_late_reply(work, binary, fallback):
    fixture = device_flow.Fixture(work, binary)
    j = Journey(fixture)
    j.install_fallback(fallback)
    device_flow.invite(fixture, "kim")
    with contextlib.ExitStack() as ownership:
        auth = device_flow.Server(fixture)
        ownership.callback(auth.kill)
        a = Runtime(j, "late-a", 1)
        ownership.callback(a.close)
        b = Runtime(j, "late-b", 2)
        ownership.callback(b.close)
        relay = Relay(a)
        ownership.callback(relay.close)
        direct = a.direct(relay.port)
        pair = j.device(auth)
        b_pair = j.device(auth)
        exact(j.enroll(a, auth, pair, pid=os.getpid(), direct=direct), "enroll relay", entry(a, None, 1, port=relay.port))
        exact(j.client("save", "a", *direct), "save relay", entry(a, "a", 2, port=relay.port))
        exact(j.enroll(b, auth, b_pair), "enroll second runtime", entry(b, None, 3))
        exact(j.client("save", "b", *b.direct()), "save second runtime", entry(b, "b", 4))
        exact(j.client("use", "a"), "select relay", entry(a, "a", 5, True, relay.port))
        replay_code = auth.poll(pair)[0]

        def hold(mutate, requests, expected=None, error=None, release=True):
            mark = relay.arm()
            invocation = [fixture.binary, "serve", "client", "status", "--profile-dir", str(j.profile), "--selected"]
            process = subprocess.Popen(invocation, cwd=fixture.root, env=fixture.env, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                check(relay.ready.wait(BOUND) and not relay.failure, "client did not reach held reply")
                if mutate is not None:
                    mutate()
                if release:
                    relay.release.set()
                out, err = process.communicate(timeout=BOUND)
                j.streams.append((out, err))
                wanted = b"" if expected is None else (json.dumps(expected, separators=(",", ":")) + "\n").encode()
                late_verdict(subprocess.CompletedProcess([], process.returncode, out, err),
                             wanted_code=0 if error is None else 1, wanted_out=wanted,
                             wanted_err=b"" if error is None else ERROR + error.encode() + b"\n",
                             requests=relay.requests[mark:], expected_requests=requests,
                             fallback=len(fallback.requests) if fallback else 0, replay_code=replay_code)
            finally:
                relay.release.set()
                if process.poll() is None:
                    process.kill()
                process.communicate(timeout=BOUND)

        traces = json.loads(Path(__file__).with_name("selection_traces.json").read_text())

        def replay_trace(name, mutate, selected=None):
            witness = traces[name]
            output = selected if witness["stdout"] == "A" else None
            check((witness["exit"], witness["stdout"]) in ((0, "A"), (1, "")) and
                  (witness["exit"] == 0) == (output is not None), "invalid saved selection trace")
            hold(mutate, witness["managedHttp"], output, witness.get("reason"))

        replay_trace("held_no_change", None, status(a, "a", 5))
        hold(None, [200], error="service transport unavailable", release=False)
        hold(lambda: exact(j.client("use", "b"), "switch held read", entry(b, "b", 6, True)),
             [200], error="stale service selection")
        exact(j.client("use", "a"), "select A again", entry(a, "a", 7, True, relay.port))

        def aba():
            exact(j.client("use", "b"), "ABA switch to B", entry(b, "b", 8, True))
            exact(j.client("use", "a"), "ABA switch back to A", entry(a, "a", 9, True, relay.port))

        hold(aba, [200], error="stale service selection")
        token = a.delivery.read_bytes()

        def substitution():
            # Same inode and mode, different otherwise valid-looking contents.
            a.delivery.write_bytes(b"nk1_" + (b"0" if token[4:5] != b"0" else b"1") + token[5:])

        hold(substitution, [200], error="stale service selection")
        a.delivery.write_bytes(token)

        for response in (b"", b"HTTP/1.1 302 Found\r\nContent-Length: 0\r\n\r\n",
                         b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{}"):
            relay.override = response
            exact(j.client("status", "--selected"), "disconnected or malformed relay reply", error="service read denied")
        for bad in (
            {"data": {"sessionStatus": dict(a.facts, sessionId="8")}},
            {"data": {"sessionStatus": a.facts}, "errors": []},
        ):
            encoded = json.dumps(bad).encode()
            relay.override = (b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " +
                              str(len(encoded)).encode() + b"\r\n\r\n" + encoded)
            exact(j.client("status", "--selected"), "invalid GraphQL envelope", error="service read denied")
        relay.override = None
        replay_trace("held_service_revoke", a.revoke)

        def replace_a(revision, pair=None, through_relay=True):
            port = relay.port if through_relay else None
            old_entry = entry(a, "a", revision)
            old_entry["entry"]["endpoint"] = relay_address[0]
            exact(j.client("remove", "a"), "retire old binding", old_entry)
            a.issue(a.generation)
            direct = a.direct(port)
            if pair is None:
                pair = j.device(auth)
            pid = os.getpid() if through_relay else a.pid
            exact(j.enroll(a, auth, pair, pid=pid, direct=direct), "fresh A enrollment",
                  entry(a, None, revision+1, port=port))
            exact(j.client("save", "a", *direct), "save new A", entry(a, "a", revision+2, port=port))
            exact(j.client("use", "a"), "select new A", entry(a, "a", revision+3, True, port))
            relay_address[0] = direct[1]
            return pair

        relay_address = [direct[1]]
        human = replace_a(10)

        def revoke_human():
            check(fixture.auth("revoke-device", "--", human["deviceID"])[0] == 0, "revoke human session")

        hold(revoke_human, [200], error="service read denied")
        check(a.managed()[0] == 200, "human revoke leaves upstream status grant authorized")
        replace_a(14)
        hold(lambda: replace_a(18, through_relay=False), [200], error="stale service selection")
        exact(j.client("status", "--selected"), "fresh A after remove and recreate", status(a, "a", 21))

        replace_a(22)

        def switch_and_revoke():
            exact(j.client("use", "b"), "switch during successful A reply", entry(b, "b", 26, True))
            a.revoke()
            exact(j.client("status", "--selected"), "B while A is held", status(b, "b", 26))

        replay_trace("held_switch_and_service_revoke", switch_and_revoke)
        exact(j.client("status", "--selected"), "B persists after held A", status(b, "b", 26))
        replace_a(27)

        def mount_new_generation():
            path = j.credentials / secrets.token_hex(16)
            result = j.command("service", "key", "issue", *a.args("3"), "--ttl", "300", "--out", path)
            check(result.returncode == 0 and not result.stderr, "issue younger generation")
            j.secrets.append(path.read_bytes().strip())
            newer, _ = a.launch("3")
            ownership.callback(a.reap, newer)

        hold(mount_new_generation, [200, 401], error="service read denied")
        exact(j.client("show", "a"), "fenced A remains inspectable", entry(a, "a", 30, True, relay.port))
        j.no_leaks()


def run(work, binary, fallback):
    # Observe the same local record from both journeys while each journey
    # keeps its auth and run stores in a distinct scratch directory.
    saved_service_selection(work, binary, fallback)
    revoked_generation_late_reply(work, binary, fallback)
