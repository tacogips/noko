"""Real `noko drone approve` and `noko mesh serve` processes over private roots.

usage: cli_check.py NOKO SEED SCRATCH

NOKO is a debug or -o:speed build and SEED adds pending proposals through the
production store. SCRATCH is an empty private directory with a resolved path.
Requests reach only the loopback address the served process announces.
"""
import http.client
import json
import os
from pathlib import Path
import re
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time

sys.path.append(str(Path(__file__).resolve().parents[1]))
import owned  # noqa: E402

# Deadlines of the readiness line and of the exit of a served process.
READY_SECONDS = 30.0
STOP_SECONDS = 30.0
LISTENING = re.compile(rb"listening (127\.0\.0\.1|\[::1\]):([1-9][0-9]{0,4})\n")

NOKO = SEED = SCRATCH = ENV = None
SOCKET = "/synthetic/tailscaled.sock"
LISTEN = "100.64.0.1:4444"
PROPOSAL_TABLES = ["proposals", "approval_tokens", "inbox_commands"]
EXPIRY = 24 * 60 * 60


def require(ok, detail):
    if not ok:
        raise AssertionError(detail)


def fresh():
    path = Path(tempfile.mkdtemp(prefix="root.", dir=SCRATCH))
    os.chmod(path, 0o700)
    return path


def noko(*args, **variables):
    return subprocess.run([NOKO, *map(str, args)], env=dict(ENV, **variables), cwd=SCRATCH / "cwd",
                          capture_output=True, stdin=subprocess.DEVNULL, timeout=60)


def seed(root, proposal, age=0):
    subprocess.run([SEED, str(root), proposal, str(int(time.time()) - age)], env=ENV, check=True, timeout=60)


def rows(path, tables):
    db = sqlite3.connect(path, timeout=10, isolation_level=None)
    try:
        return {t: sorted(db.execute(f"SELECT * FROM {t}").fetchall(), key=repr) for t in tables}
    finally:
        db.close()


def proposals(root):
    return rows(root / "bot" / "orchestrator.sqlite", PROPOSAL_TABLES)


def approve(root, *args, code=0):
    result = noko("drone", "approve", *args, "--store", root, "--json")
    require(result.returncode == code and result.stderr == b"", (args, result))
    return json.loads(result.stdout)


def rejected(root, proposal, reason, *flags):
    reply = approve(root, proposal, *flags, code=1)
    require(reply == {"outcome": "rejected", "reason": reason}, (proposal, reply))


def check_approval():
    root = fresh()
    for proposal in ["p-approve", "p-reject"]:
        seed(root, proposal)
    seed(root, "p-old", age=EXPIRY + 60)

    result = noko("drone", "approve", "p-approve", NOKO_DRONE_ROOT=str(root))
    require(result.returncode == 0 and result.stderr == b"", result)
    require(result.stdout == b"outcome: ok\noperation: noko.drone.approve\nproposal_id: p-approve\n"
            b"status: Approved\ncontinuation: true\n", result.stdout)
    stored = proposals(root)
    status = {r[0]: r[4] for r in stored["proposals"]}
    require(status == {"p-approve": "Approved", "p-reject": "Pending", "p-old": "Pending"}, status)
    require(len(stored["approval_tokens"]) == 1, stored)
    token = stored["approval_tokens"][0]
    require(len(token[0]) == 32 and token[1:] == ("digest-fixture", "Human", "local", 0), token)
    require([r[:3] for r in stored["inbox_commands"]] ==
            [("continue-approved:p-approve", "ContinueApproved", "p-approve")], stored)
    for flags in [(), ("--reject",)]:
        rejected(root, "p-approve", "proposal_already_decided", *flags)
    require(proposals(root) == stored, "a repeated resolution changed rows")

    reply = approve(root, "p-reject", "--reject")
    require(reply == {"outcome": "ok", "operation": "noko.drone.approve", "proposal_id": "p-reject",
                      "status": "Rejected", "continuation": False}, reply)
    after = proposals(root)
    require(after["approval_tokens"] == stored["approval_tokens"]
            and after["inbox_commands"] == stored["inbox_commands"], "a rejection issued a continuation")
    for flags in [(), ("--reject",)]:
        rejected(root, "p-reject", "proposal_already_decided", *flags)
    require(proposals(root) == after, "a repeated resolution changed rows")

    rejected(root, "p-unknown", "proposal_not_found")
    require(proposals(root) == after, "an unknown proposal changed rows")
    rejected(root, "p-old", "proposal_expired")
    rejected(root, "p-old", "proposal_already_decided")
    expired = proposals(root)
    require({r[0]: r[4] for r in expired["proposals"]}["p-old"] == "Expired", expired)
    require(expired["approval_tokens"] == after["approval_tokens"]
            and expired["inbox_commands"] == after["inbox_commands"], "expiry issued a continuation")


def check_refusals():
    empty = fresh()
    rejected(empty, "p", "proposal_not_found")
    require(list(empty.iterdir()) == [], "a missing store was created")
    rejected(empty / "absent", "p", "proposal_not_found")
    require(list(empty.iterdir()) == [], "a missing root was created")

    result = noko("drone", "approve", "p")
    require(result.returncode == 1 and result.stdout == b"outcome: denied\nreason: private_store_root_required\n", result)

    root = fresh()
    seed(root, "p")
    before = proposals(root)
    os.chmod(root, 0o755)
    reply = approve(root, "p", code=1)
    require(reply == {"outcome": "unsafe", "reason": "unsafe_store"}, reply)
    os.chmod(root, 0o700)
    for args in [[], ["a b"], ["a/b"], ["p", "q"], ["p", "--reject", "--reject"], ["p", "--unknown-secret"],
                 ["p", "--store"], ["p", "--store", "relative"], ["synthetic private value"]]:
        result = noko("drone", "approve", *args, NOKO_DRONE_ROOT=str(root))
        require(result.returncode == 2 and result.stdout == b"", (args, result))
        require(b"secret" not in result.stderr and b"private value" not in result.stderr, "input was repeated")
    require(proposals(root) == before, "a refusal changed rows")

    for args in [["approve", "--help"], ["--help"]]:
        result = noko("drone", *args)
        require(result.returncode == 0 and b"noko drone approve <proposal-id> [--reject]" in result.stdout, result)

    children = [subprocess.Popen([NOKO, "drone", "approve", "p", "--store", str(root)], env=ENV,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(6)]
    codes = []
    for child in children:
        child.communicate(timeout=60)
        codes.append(child.returncode)
    require(sorted(codes) == [0, 1, 1, 1, 1, 1], codes)
    require(len(proposals(root)["inbox_commands"]) == 1, "a race enqueued twice")


def mesh_init(role):
    root = fresh()
    args = ["mesh", "init", "--env-id", "node-" + role, "--role", role, "--tailscale-socket", SOCKET]
    if role == "sub":
        args += ["--listen", LISTEN]
    result = noko(*args, NOKO_MESH_ROOT=str(root))
    require(result.returncode == 0, result)
    return root


def serve_refused(root, message, **variables):
    result = noko("mesh", "serve", NOKO_MESH_ROOT=str(root), **variables)
    require(result.returncode == 1 and result.stdout == b"", result)
    require(result.stderr == f"noko: error: {message}\n".encode(), result.stderr)


def check_serve_admission():
    loopback = {"NOKO_MESH_LOCAL_BIND": "127.0.0.1:0"}
    empty = fresh()
    serve_refused(empty, "mesh is not configured", **loopback)
    require(list(empty.iterdir()) == [], "serve touched storage")

    main = mesh_init("main")
    before = (main / "mesh" / "mesh.sqlite").read_bytes()
    serve_refused(main, "mesh serve requires the Sub role", **loopback)
    require((main / "mesh" / "mesh.sqlite").read_bytes() == before, "a refusal changed the store")

    sub = mesh_init("sub")
    before = (sub / "mesh" / "mesh.sqlite").read_bytes()
    for bind in ["0.0.0.0:0", "100.64.0.1:0", "localhost:0", ""]:
        serve_refused(sub, "local bind address must be loopback", NOKO_MESH_LOCAL_BIND=bind)
    serve_refused(sub, "live Tailscale peer federation is unavailable")
    for bound in ["0", "-1", "two"]:
        serve_refused(sub, "NOKO_MESH_SERVE_MAX_REQUESTS must be a positive integer",
                      NOKO_MESH_SERVE_MAX_REQUESTS=bound, **loopback)
    require((sub / "mesh" / "mesh.sqlite").read_bytes() == before, "a refusal changed the store")


class Server:
    def __init__(self, root, bind="127.0.0.1:0", **variables):
        env = dict(ENV, NOKO_MESH_ROOT=str(root), NOKO_MESH_LOCAL_BIND=bind, **variables)
        self.process = subprocess.Popen([NOKO, "mesh", "serve"], env=env, cwd=SCRATCH / "cwd",
                                        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

        self.ended = None

    def __enter__(self):
        def ready(process):
            line = owned.read_line(process.stdout, READY_SECONDS)
            found = LISTENING.fullmatch(line)
            require(found and int(found.group(2)) <= 65535, f"bad readiness line {line[:200]!r}")
            return found

        found = owned.started(self.process, ready)
        self.host, self.port = found.group(1).decode().strip("[]"), int(found.group(2))
        return self

    def __exit__(self, *_):
        if self.ended is None and self.process.poll() is None:
            self.process.kill()
        self.collect()

    def collect(self):
        """Drains and collects the server once. Returns what it left."""
        if self.ended is None:
            self.ended = owned.settle(self.process, STOP_SECONDS)
        return self.ended

    def request(self, method, path, body=None):
        connection = http.client.HTTPConnection(self.host, self.port, timeout=30)
        try:
            connection.request(method, path, body=body)
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def raw(self, data):
        with socket.create_connection((self.host, self.port), timeout=30) as client:
            client.sendall(data)
            reply = b""
            while chunk := client.recv(4096):
                reply += chunk
        return reply

    def stopped(self):
        """The server ended by itself: clean exit and nothing more written."""
        ended = self.collect()
        require(not ended.timed_out and not ended.errors and ended.code == 0 and ended.out == b""
                and ended.err == b"", ended)


def check_serving():
    root = mesh_init("sub")
    database = root / "mesh" / "mesh.sqlite"
    result = noko("mesh", "peer", "add", "primary", "--peer-id", "id:primary", "--role", "main",
                  NOKO_MESH_ROOT=str(root))
    require(result.returncode == 0, result)
    task = json.dumps({"task_id": "t-1", "topic": "topic:alpha", "payload": "synthetic work"})
    conflict = (409, {"error": "sub task already exists"})
    with Server(root) as server:
        require(server.host == "127.0.0.1" and server.port > 0, (server.host, server.port))
        require(server.request("GET", "/health") == (200, {
            "env_id": "node-sub", "role": "sub", "listen": LISTEN, "tailscale_federation": "unavailable"}), "health")
        counts = {"env_id": "node-sub", "role": "sub", "peer_count": 1, "sub_task_count": 0, "outbox_count": 0}
        require(server.request("GET", "/status") == (200, counts), "empty status")
        require(server.request("POST", "/sub/task", task) == (201, {"task_id": "t-1", "status": "pending"}), "admit")
        stored = rows(database, ["sub_tasks", "outbox"])
        require([r[:4] for r in stored["sub_tasks"]] == [("t-1", "topic:alpha", "synthetic work", "pending")], stored)
        require(stored["outbox"] == [("sub-task:t-1", "primary", b"synthetic work")], stored)
        require(server.request("POST", "/sub/task", task) == conflict, "duplicate")
        require(server.request("POST", "/sub/task", '{"task_id":"t-2"}') == (400, {"error": "invalid sub task"}), "body")
        require(server.request("POST", "/sub/launch", task) ==
                (503, {"error": "local drone launcher unavailable"}), "launch")
        require(server.request("POST", "/federation/dial", "{}") ==
                (503, {"error": "live Tailscale peer federation is unavailable"}), "dial")
        require(server.request("GET", "/nope") == (404, {"error": "unknown route"}), "route")
        reply = server.raw(b"POST /sub/task HTTP/1.1\r\nContent-Length: 70000\r\n\r\n")
        require(reply.startswith(b"HTTP/1.1 413 "), reply)
        reply = server.raw(b"nonsense\r\n\r\n")
        require(reply.startswith(b"HTTP/1.1 400 "), reply)
        require(rows(database, ["sub_tasks", "outbox"]) == stored, "a refused request changed rows")
        server.process.send_signal(signal.SIGTERM)
        server.stopped()

    with Server(root, NOKO_MESH_SERVE_MAX_REQUESTS="2") as server:
        counts.update(sub_task_count=1, outbox_count=1)
        require(server.request("GET", "/status") == (200, counts), "rows did not survive a restart")
        require(server.request("POST", "/sub/task", task) == conflict, "duplicate after restart")
        server.stopped()

    with Server(root, bind="[::1]:0", NOKO_MESH_SERVE_MAX_REQUESTS="1") as server:
        require(server.host == "::1", server.host)
        require(server.request("GET", "/health")[0] == 200, "ipv6 health")
        server.stopped()

    with Server(root) as server:
        server.process.send_signal(signal.SIGINT)
        server.stopped()


def main():
    global NOKO, SEED, SCRATCH, ENV
    NOKO, SEED, scratch = sys.argv[1:4]
    SCRATCH = Path(scratch).resolve()
    for name in ["home", "cwd", "tmp"]:
        (SCRATCH / name).mkdir(mode=0o700)
    ENV = {"HOME": str(SCRATCH / "home"), "PATH": "/usr/bin:/bin", "TMPDIR": str(SCRATCH / "tmp")}
    checks = [check_approval, check_refusals, check_serve_admission, check_serving]
    for check in checks:
        check()
        print("ok", check.__name__, flush=True)
    require(list((SCRATCH / "home").iterdir()) == [] and list((SCRATCH / "cwd").iterdir()) == [],
            "home or cwd was written")
    print(f"mesh drone CLI checks ok ({len(checks)} groups)")


if __name__ == "__main__":
    main()
