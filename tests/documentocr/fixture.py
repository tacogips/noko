"""Synthetic HTTPS peers and real bound-login setup for the OCR CLI tests."""

from contextlib import ExitStack
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qs, parse_qsl, urlencode, urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tests/connector_base"), str(ROOT / "tests/provider_transport/loopback_tls")]
from pki import Pki
from server import Server, reply

API = "us-documentai.googleapis.com"
OAUTH = "oauth2.googleapis.com"
STORAGE = "storage.googleapis.com"
CLIENT = "ocr-fixture.apps.googleusercontent.test"
SUBJECT = "fixture-user"
CLOUD = "https://www.googleapis.com/auth/cloud-platform"
GCS = "https://www.googleapis.com/auth/devstorage.read_only"
NOW = 1798680000
FAMILY = "google-document-ocr"
BASE = "projects.locations.processors."
GET_OPERATION = "projects.locations.operations.get"
PROJECT = "projects/demo/locations/us"
PROCESSOR = PROJECT + "/processors/scanner"
OPERATION = PROJECT + "/operations/job1"


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def answer(value, status=200):
    return reply(status, compact(value).encode(), [("Content-Type", "application/json")])


def private_file(path, data):
    path.write_bytes(data if isinstance(data, bytes) else data.encode())
    path.chmod(0o600)
    return path


def limit(count=1, pages=1, size=16 * 1024 * 1024):
    return {"bytes": size, "count": count, "pages": pages}


class Fixture:
    def __init__(self, stack, binary, workspace):
        self.binary = binary
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=workspace))).resolve()
        self.home = self.root / "home"
        self.app = self.home / ".noko" / "nokoapp"
        for directory in (self.home, self.home / ".noko", self.app):
            directory.mkdir(mode=0o700)
        self.api_action = lambda req: answer({"unexpected": True}, 500)
        self.storage_action = lambda req: answer({"unexpected": True}, 500)
        self.oauth_tokens = {}
        self.current = None
        self.oauth_audience = CLIENT
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "LC_ALL": "C",
                    "NOKO_OCR_TEST_NOW": str(NOW)}
        for role, domain, action in (
            ("API", API, lambda request: self.api_action(request)),
            ("STORAGE", STORAGE, lambda request: self.storage_action(request)),
            ("OAUTH", OAUTH, self.oauth_action),
        ):
            ca = self.root / role.lower()
            ca.mkdir(mode=0o700)
            pki = Pki.generate(ca, domain=domain)
            peer = stack.enter_context(Server(*pki.leaves["good"], script=action))
            setattr(self, role.lower(), peer)
            self.env[f"NOKO_OCR_TEST_{role}_PORT"] = str(peer.port)
            self.env[f"NOKO_OCR_TEST_{role}_CA"] = str(pki.ca_pem)
        self.client = private_file(self.app / "client.json", compact({
            "installed": {"client_id": CLIENT, "client_secret": "canary-private",
                          "redirect_uris": ["http://127.0.0.1"],
                          "auth_uri": "https://accounts.google.com/o/oauth2/auth",
                          "token_uri": "https://oauth2.googleapis.com/token"},
        }))

    def token(self, account):
        return f"canary-access-{account}"

    def oauth_action(self, req):
        assert req["method"] == "POST", req["method"]
        fields = dict(parse_qsl(req["body"].decode()))
        if req["path"] == "/token":
            if fields.get("grant_type") == "authorization_code":
                account = fields["code"].removeprefix("canary-code-")
            else:
                assert fields.get("grant_type") == "refresh_token"
                account = fields["refresh_token"].removeprefix("canary-refresh-")
            scope = self.oauth_tokens[account]
            return answer({"access_token": self.token(account), "refresh_token": f"canary-refresh-{account}",
                           "token_type": "Bearer", "expires_in": 3600, "scope": scope})
        if req["path"] == "/tokeninfo":
            account = fields["access_token"].removeprefix("canary-access-")
            return answer({"sub": SUBJECT, "aud": self.oauth_audience, "scope": self.oauth_tokens[account]})
        if req["path"] == "/revoke":
            assert fields["token"].startswith("canary-refresh-")
            return answer({})
        raise AssertionError(req["path"])

    def policy(self, account, role, rights, target, family=FAMILY):
        stat = self.app.stat()
        return {
            "version": 1, "owner": {"uid": os.geteuid(), "device": stat.st_dev, "inode": stat.st_ino},
            "family": family, "account": account, "subject": SUBJECT, "role": role,
            "origin": "https://" + (STORAGE if family == "google-storage" else API),
            "credentialKind": "google-oauth", "clientId": CLIENT, "operations": sorted(rights),
            "targets": target, "limits": rights,
        }

    def spawn(self, *args):
        return subprocess.Popen([self.binary, *args], env=self.env, cwd=self.root,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def output(self, p, expected, prefix=b"", *, first_line=False):
        try:
            out, err = p.communicate(timeout=25)
        except subprocess.TimeoutExpired:
            p.kill()
            p.communicate()
            raise
        assert p.returncode in expected, (p.args, p.returncode, out, prefix + err)
        assert b"canary-" not in out and b"canary-" not in prefix + err, (out, prefix + err)
        return json.loads(out.splitlines()[0] if first_line else out) if out else None

    def run(self, *args, expected=(0,)):
        return self.output(self.spawn(*args), expected)

    def login(self, account, role, rights, target, family=FAMILY, *, expected=(0,), duplicate=False):
        self.oauth_tokens[account] = GCS if family == "google-storage" else CLOUD
        policy = self.policy(account, role, rights, target, family)
        path = private_file(self.app / (account + ".json"), compact(policy))
        proc = self.spawn("google", "auth", "login", "--account", account, "--service", family + ":" + role,
                          "--policy", str(path), "--no-browser", "--client-file", str(self.client), "--timeout", "5")
        data = b""
        url = None
        try:
            end = time.monotonic() + 8
            while time.monotonic() < end:
                readable, _, _ = select.select([proc.stderr], [], [], max(0, end - time.monotonic()))
                if not readable:
                    break
                chunk = os.read(proc.stderr.fileno(), 4096)
                if not chunk:
                    break
                data += chunk
                lines = data.splitlines(keepends=True)
                matches = [line.strip() for line in lines if line.startswith(b"https://") and line.endswith(b"\n")]
                if matches:
                    url = matches[0].decode()
                    break
            assert url, data
            query = parse_qs(urlsplit(url).query)
            assert query["scope"] == [self.oauth_tokens[account]]
            assert query["code_challenge_method"] == ["S256"]
            back = urlsplit(query["redirect_uri"][0])
            state = query["state"][0]
            assert back.hostname == "127.0.0.1"
            sent = [("state", state), ("code", "canary-code-" + account)]
            if duplicate:
                sent += [("state", state)]
            with socket.create_connection(("127.0.0.1", back.port), timeout=5) as conn:
                request = f"GET {back.path}?{urlencode(sent)} HTTP/1.1\r\nHost: 127.0.0.1:{back.port}\r\nConnection: close\r\n\r\n"
                conn.sendall(request.encode())
                conn.recv(8192)
            result = self.output(proc, expected, data)
            if result:
                assert result["role"] == family + ":" + role
            return result
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate()

    def command(self, operation, account, *params, expected=(0,), grant=None):
        canonical = operation.removeprefix("documentai.")
        return self.run("connector", FAMILY, operation, "--account", account, "--grant",
                        grant or canonical, *params, expected=expected)


def target(api="v1", **more):
    return {"api": api, "project": "demo", "location": "us", **more}


def argv(*more):
    return ("--project", "demo", "--location", "us", *more)


def confirmation(plan):
    assert plan["state"] == "planned" and len(plan["confirm"]) == 64 and len(plan["id"]) == 32
    return ("--apply", plan["id"], "--confirm", plan["confirm"])


def main(test):
    if len(sys.argv) != 3:
        raise SystemExit(f"usage: {sys.argv[0]} NOKO_FIXTURE WORKDIR")
    with ExitStack() as stack:
        f = Fixture(stack, str(Path(sys.argv[1]).resolve()), Path(sys.argv[2]).resolve())
        test(f)
