"""Private test roots, real process invocations and loopback request evidence."""
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from threading import Lock

from stage import REPO

for path in ("odin/catalog", "tests/connector_base", "tests/provider_transport/loopback_tls"):
    sys.path.insert(0, str(REPO / path))

from fixture_fds import fd_env, fixture_fds
from pki import Pki
from server import Server, reply

OAUTH, DOCS, SHEETS, DRIVE, GMAIL, UPLOAD = HOSTS = (
    "oauth2.googleapis.com", "docs.googleapis.com", "sheets.googleapis.com",
    "www.googleapis.com", "gmail.googleapis.com", "upload.googleapis.com",
)
SCOPES = "https://www.googleapis.com/auth/"
BASE = "/gmail/v1/users/me/"
CANARY = b"canary-productivity-"
ACCESS = "Bearer canary-productivity-access"
FRESH_EXPIRY = 4_102_444_800  # 2100-01-01 UTC, including the legacy collection path


def compact(value):
    return json.dumps(value, separators=(",", ":")).encode()


def response(value, status=200):
    return reply(status, compact(value), [("Content-Type", "application/json")])


def box(ports):
    profile = ('(version 1) (allow default) (deny network*) '
               '(deny mach-lookup (global-name "com.apple.mDNSResponder")) '
               '(deny mach-lookup (global-name "com.apple.mDNSResponderHelper")) '
               '(deny mach-lookup (global-name "com.apple.networkd"))')
    for port in ports:
        profile += f' (allow network-outbound (remote tcp "localhost:{port}"))'
    return ["/usr/bin/sandbox-exec", "-p", profile]


def write_private(path, data):
    with open(path, "xb", opener=lambda name, flags: os.open(name, flags, 0o600)) as stream:
        stream.write(data)


def native(op, account, **operands):
    return {"op": op, "version": 1, "account": account, "operands": operands}


def definition(name, operation):
    # The native step takes literal operands and follows an ordinary literal entry.
    return {"format": "noko-plan-2", "id": name, "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "start"},
                      {"id": "target", "kind": "native", "native": operation}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "use", "nodeId": "target"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "use"}}]}


def generate_pki(root):
    root.mkdir(mode=0o700)
    for host in HOSTS:
        parent = root / host
        parent.mkdir(mode=0o700)
        Pki.generate(parent, domain=host)


class Journey:
    def __init__(self, binary, root, pki):
        self.binary, self.root, self.pki = binary, root, pki
        self.home, self.runs, self.logs = (root / leaf for leaf in ("home", "runs", "logs"))
        for directory in (root, self.home, self.runs, self.logs,
                          *(self.home / leaf for leaf in ("config", "store", "project", "tmp"))):
            directory.mkdir(mode=0o700)
        self.sequence = 0
        self.log_lock = Lock()
        self.peers = {}
        self.stack = ExitStack()
        self.env = {"HOME": str(self.home), "TMPDIR": str(self.home / "tmp"),
                    "LC_ALL": "C", "PATH": "/usr/bin:/bin", "OTEL_SDK_DISABLED": "true",
                    "PRODUCTIVITY_FIXTURE_PKI": str(self.pki)}

    def __enter__(self):
        with ExitStack() as cleanup:
            for host in HOSTS:
                pair = Pki.open(self.pki / host / "pki", domain=host).leaves["good"]
                peer = cleanup.enter_context(Server(*pair, [response({"error": "unexpected call"}, 500)]))
                self.peers[host] = peer
            self.ports = [self.peers[host].port for host in HOSTS]
            self.env["PRODUCTIVITY_FIXTURE_PORTS"] = ",".join(map(str, self.ports))
            self.cli("workflow", "catalog", "init", catalog=True)
            self.stack = cleanup.pop_all()
        return self

    def __exit__(self, *details):
        self.stack.__exit__(*details)

    def cli(self, *args, catalog=False, data=None, status=0, extra_env=None, stderr=None):
        with self.log_lock:
            self.sequence += 1
            prefix = self.logs / f"{self.sequence:03d}"
        env = dict(self.env, **(extra_env or {}))
        argv = [*box(self.ports), str(self.binary), *map(str, args)]
        with ExitStack() as cleanup:
            fds = ()
            if catalog:
                fds = cleanup.enter_context(fixture_fds(self.home))
                fd_env(env, fds)
            try:
                run = subprocess.run(argv, cwd=self.home, env=env, input=data if data is not None else b"",
                                     capture_output=True, pass_fds=fds, timeout=60)
            except subprocess.TimeoutExpired as timeout:
                write_private(prefix.with_suffix(".stdout"), timeout.stdout or b"")
                write_private(prefix.with_suffix(".stderr"), timeout.stderr or b"")
                write_private(prefix.with_suffix(".exit"), b"timeout\n")
                raise
        write_private(prefix.with_suffix(".stdout"), run.stdout)
        write_private(prefix.with_suffix(".stderr"), run.stderr)
        write_private(prefix.with_suffix(".exit"), f"{run.returncode}\n".encode())
        if isinstance(status, tuple):
            assert run.returncode in status, (args[:3], prefix)
        else:
            assert (run.returncode != 0 if status is None else run.returncode == status), (args[:3], prefix)
        assert CANARY not in run.stdout + run.stderr, prefix
        if stderr is not None:
            assert run.stderr == stderr, prefix
        if status == 0:
            assert not run.stderr, prefix
        return run.stdout

    def seed(self, account, scopes, expiry=FRESH_EXPIRY):
        self.cli("productivity-fixture-seed", account, scopes, expiry)

    def register(self, name, operation, *, encode=compact, status=0, stderr=None):
        source = encode(definition(name, operation)) + b"\n"
        path = self.home / "project" / (name + ".json")
        write_private(path, source)
        out = self.cli("workflow", "register", path.name, "--output", "json",
                       catalog=True, status=status, stderr=stderr)
        if status != 0:
            assert out == b""
            assert self.cli("workflow", "catalog", "show", name, catalog=True,
                            status=1, stderr=b"Missing\n") == b""
            return None
        registered = json.loads(out)
        digest = hashlib.sha256(source).hexdigest()
        shown = json.loads(self.cli("workflow", "catalog", "show", name, catalog=True))
        assert registered["id"] == registered["workflow_id"] == shown["id"] == name
        assert registered["digest"] == shown["revision"] == digest
        token = shown["snapshot"]
        assert re.fullmatch(rf"[0-9a-f]{{32}}/{re.escape(name)}/1", token)
        assert registered["revision"] == 1
        assert shown["graph"] == {"entry": 0, "max_issues": 256, "node_steps": [1, 1],
                                 "step_node": [0, 1], "edges": [[0, 1]]}
        assert self.cli("workflow", "catalog", "export", name, token, catalog=True) == source
        return token

    def review(self, op, account, token, *rights, data=None, step="use", status=0):
        family, suffix = op.split(".", 1)
        raw = self.cli("connector", family, suffix, "--account", account, "--grant", suffix,
                       "--plan", "--snapshot", token, "--step", step, *rights,
                       data=data, catalog=True, status=status)
        if status != 0:
            return None
        if family == "calendar":
            response = raw.decode()
            ids = re.findall(r"^ID: ([0-9a-f]{32})$", response, re.MULTILINE)
            confirmations = re.findall(r"^Confirmation: ([0-9a-f]{64})$", response, re.MULTILINE)
            assert len(ids) == len(confirmations) == 1, (family, suffix)
            review_id, confirmation = ids[0], confirmations[0]
        else:
            preview = json.loads(raw)
            review_id, confirmation = preview["id"], preview["confirmation"]
        assert re.fullmatch("[0-9a-f]{32}", review_id)
        assert re.fullmatch("[0-9a-f]{64}", confirmation)
        return "--connector-apply", review_id, "--connector-confirm", confirmation

    def run(self, rid, grant, *rights, token=None, status=0, extra_env=None):
        args = ["workflow", "run" if token else "resume", "--store", self.runs, "--run-id", rid]
        if token:
            args += ["--catalog-snapshot", token]
        args += ["--authorize-launch"]
        if grant:
            args += ["--connector-grant", grant]
        return self.cli(*args, *rights, catalog=bool(token), status=status, extra_env=extra_env)

    def status(self, rid):
        return json.loads(self.cli("workflow", "status", "--store", self.runs, "--run-id", rid))

    def results(self, rid):
        folder = self.runs / f"h-{rid:016x}"
        results = {path.name: path.read_bytes() for path in folder.glob("r-*")}
        assert all(CANARY not in raw for raw in results.values()), folder
        return results

    def reopen(self, rid, grant, *rights):
        before, traffic = self.results(rid), self.traffic()
        assert len(before) == 1, (rid, list(before))
        result = next(iter(before.values()))
        expected = {"size": str(len(result)), "hash": hashlib.sha256(result).hexdigest()}
        checked = self.status(rid)
        assert checked["terminal"]["sink"] == expected
        assert any(row.get("output") == expected for row in checked["receipts"])
        self.run(rid, grant, *rights)
        restored = self.status(rid)
        assert restored["terminal"]["cause"] == "succeeded"
        assert restored["terminal"]["sink"] == expected
        assert restored["receipts"][:len(checked["receipts"])] == checked["receipts"]
        assert self.results(rid) == before
        self.no_traffic_since(traffic)
        return result

    def traffic(self):
        return {host: (peer.connections, len(peer.requests)) for host, peer in self.peers.items()}

    def no_traffic_since(self, earlier):
        assert self.traffic() == earlier, (earlier, self.traffic())

    def wire(self, host, earlier, expected):
        # Each completed request in this fixture opens and closes one TLS connection.
        other_hosts = set(self.peers) - {host}
        after = self.traffic()
        assert all(after[key] == earlier[key] for key in other_hosts), (earlier, after)
        peer = self.peers[host]
        assert peer.connections - earlier[host][0] == len(expected), (host, earlier, after)
        requests = peer.requests[earlier[host][1]:]
        assert [(item["method"], item["path"], item["body"]) for item in requests] == expected
        for item in requests:
            assert [v for k, v in item["headers"] if k.lower() == "authorization"] == [ACCESS]
        return requests
