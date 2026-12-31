#!/usr/bin/env python3
"""Acceptance of the local key settings over real loopback HTTP.

Usage: journey.py WORK NOKO... or journey.py desktop-owner WORK NOKO DRIVER. Run by `verify:web-settings`. Every HOME is
synthetic and lives below WORK. Each child is owned, bounded and reaped. Tokens
are compared, never printed.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import sys

sys.path.append(str(Path(__file__).resolve().parents[1] / "local_web"))
from cli import API_404, Fixture, Server, bootstrap, check, expect, gate, mode, parse, read_all  # noqa: E402

KEYS = "/api/v1/settings/api-keys"
OPEN = "/api/v1/settings/server/open"
JSON = "Content-Type: application/json"
INTENT = "X-Noko-Settings-Write: 1"
TOKEN = re.compile(r"noko_[A-Za-z0-9_-]{43}")
MUTATIONS = (("POST", KEYS), ("PUT", KEYS), ("DELETE", KEYS), ("POST", OPEN))
BODY_MAX = 4096
MISSING = b'{"name":"ci","scope":"operate"}'


def compact(value):
    return json.dumps(value, separators=(",", ":")).encode()


def listing(require, revision, keys):
    return compact({"requireClientKey": require, "revision": revision, "keys": keys})


EMPTY = listing(True, 0, [])


def fixture(work, binary, name, profile="default", enable=True, write=True):
    f = Fixture(work, binary, name)
    if enable:
        f.env["NOKO_SETTINGS_PROFILE"] = profile
    if write:
        f.env["NOKO_SETTINGS_WRITE_PROFILE"] = profile
    return f


def store_dir(f, profile="default"):
    return f.state / "web-settings" / profile


class Client:
    def __init__(self, server, profile="default"):
        self.server = server
        self.token = bootstrap(server, profile)
        self.origin = f"Origin: http://127.0.0.1:{server.port}"
        self.csrf = f"X-Noko-CSRF: {self.token}"
        self.profile = f"X-Noko-Profile: {profile}"

    def read_headers(self):
        return [self.profile, self.origin, self.csrf]

    def write_headers(self):
        return [*self.read_headers(), INTENT, JSON]

    def read(self):
        return self.server.get(KEYS, self.read_headers())

    def call(self, method, path, body):
        return self.server.get(path, self.write_headers(), method=method, body=body)

    def head(self, method, path, headers, length):
        lines = [f"{method} {path} HTTP/1.1", f"Host: 127.0.0.1:{self.server.port}", *headers]
        if length is not None:
            lines.append(f"Content-Length: {length}")
        return ("\r\n".join(lines) + "\r\n\r\n").encode()


def pinned(server, mutations_only=False):
    """The five historical responses. The mutations keep theirs when mounted."""
    origin = f"Origin: http://127.0.0.1:{server.port}"
    if not mutations_only:
        expect(server.get(KEYS), 404, API_404)
    for method, path in MUTATIONS:
        expect(server.get(path, [origin, JSON], method=method, body=b"{}"), 403, gate("invalid_csrf"))


def disabled(work, binary):
    f = fixture(work, binary, "disabled", enable=False, write=False)
    with Server(f, "--port", "0") as server:
        pinned(server)
        client = Client(server)
        expect(client.read(), 404, API_404)
        for method, path in MUTATIONS:
            expect(client.call(method, path, b"{}"), 404, API_404)
        server.stop()
    check(not (f.state / "web-settings").exists(), "unmounted host created a store")


def configuration(work, binary):
    cases = [{"NOKO_SETTINGS_PROFILE": "other"}, {"NOKO_SETTINGS_PROFILE": ""},
             {"NOKO_SETTINGS_WRITE_PROFILE": "default"},
             {"NOKO_SETTINGS_PROFILE": "default", "NOKO_SETTINGS_WRITE_PROFILE": "other"}]
    for extra in cases:
        f = fixture(work, binary, "config", enable=False, write=False)
        f.env.update(extra)
        result = f.run("serve", "--port", "0")
        check(result.returncode == 2 and not result.stdout, f"startup accepted {extra}")
        check(result.stderr == b"noko serve: error: key settings must name the selected profile\n", "diagnostic")
        check(not f.record.exists(), "refused startup published")


def read_only(work, binary):
    f = fixture(work, binary, "readonly", write=False)
    with Server(f, "--port", "0") as server:
        pinned(server, mutations_only=True)
        expect(server.get(KEYS), 403, gate("invalid_csrf"))
        client = Client(server)
        expect(client.read(), 200, EMPTY)
        for method, path, body in (("POST", KEYS, MISSING), ("PUT", KEYS, b'{"requireClientKey":false}'),
                                   ("DELETE", KEYS, b'{"id":"a"}'), ("POST", OPEN, b"{}")):
            expect(client.call(method, path, body), 403, gate("settings_forbidden"))
        expect(client.read(), 200, EMPTY)
        server.stop()


def private(f, profile, token):
    directory = store_dir(f, profile)
    check(mode(directory) == 0o700 and mode(directory / "settings.db") == 0o600, "private store modes")
    digest = hashlib.sha256(token.encode()).digest()
    stored = b"".join(path.read_bytes() for path in directory.iterdir())
    check(token.encode() not in stored and token[5:].encode() not in stored, "plaintext on disk")
    check(digest in stored, "digest missing")
    for path in f.root.rglob("*"):
        if path.is_file() and not path.is_symlink():
            check(token.encode() not in path.read_bytes(), "plaintext in the fixture tree")


def journey(work, binary):
    f = fixture(work, binary, "journey", profile="team")
    with Server(f, "--port", "0", "--profile", "team") as server:
        client = Client(server, "team")
        expect(client.read(), 200, EMPTY)

        status, _, body = client.call("POST", KEYS, MISSING)
        check(status == 201, f"issue status {status}")
        issued = json.loads(body)
        token, key = issued["token"], issued["key"]
        check(TOKEN.fullmatch(token) and not token.startswith("noko_plg_"), "token shape")
        check(sorted(issued) == ["key", "revision", "token"] and issued["revision"] == 1, "issue document")
        check(re.fullmatch(r"[0-9a-f]{32}", key["id"]) and isinstance(key["createdAt"], int), "key identity")
        check(key == {"id": key["id"], "name": "ci", "purpose": "client", "workerID": None, "scope": "operate",
                      "createdAt": key["createdAt"], "expiresAt": None, "revokedAt": None,
                      "activation": "active"}, "key metadata")
        expect(client.read(), 200, listing(True, 1, [key]))
        private(f, "team", token)

        off = b'{"requireClientKey":false}'
        for _ in range(2):
            expect(client.call("PUT", KEYS, off), 200, compact({"requireClientKey": False, "revision": 2}))

        expect(client.call("DELETE", KEYS, b'{"id":"absent"}'), 404, gate("not_found"))
        revoke = compact({"id": key["id"]})
        status, _, first = client.call("DELETE", KEYS, revoke)
        check(status == 200, f"revoke status {status}")
        gone = json.loads(first)
        check(gone["revision"] == 3 and gone["key"]["activation"] == "revoked", "revocation")
        check(gone["key"] == {**key, "activation": "revoked", "revokedAt": gone["key"]["revokedAt"]}, "revoked key")
        check(isinstance(gone["key"]["revokedAt"], int), "revocation time")
        expect(client.call("DELETE", KEYS, revoke), 200, first)

        opened = compact({"enabled": True, "url": f"http://127.0.0.1:{server.port}"})
        expect(client.call("POST", OPEN, b"{}"), 200, opened)
        kept = listing(False, 3, [gone["key"]])
        expect(client.read(), 200, kept)

        result = f.run("serve", "--port", "0", "--profile", "team")
        check(result.returncode == 1 and not result.stdout, "second owner accepted")
        check(result.stderr == b"noko serve: error: cannot own the private control socket\n", "owner diagnostic")

        # A held lock fails closed and changes nothing.
        held = os.open(store_dir(f, "team"), os.O_RDONLY)
        try:
            fcntl.flock(held, fcntl.LOCK_EX)
            expect(client.read(), 503, gate("settings_unavailable"))
            for method, data in (("POST", MISSING), ("PUT", b'{"requireClientKey":true}'), ("DELETE", revoke)):
                expect(client.call(method, KEYS, data), 503, gate("settings_unavailable"))
        finally:
            os.close(held)
        expect(client.read(), 200, kept)
        old = client.token
        server.stop()

    with Server(f, "--port", "0", "--profile", "team") as server:
        client = Client(server, "team")
        expect(client.read(), 200, kept)
        stale = [client.profile, client.origin, f"X-Noko-CSRF: {old}"]
        expect(server.get(KEYS, stale), 403, gate("invalid_csrf"))
        server.stop()


def refusals(work, binary):
    f = fixture(work, binary, "refusals")
    with Server(f, "--port", "0") as server:
        client = Client(server)

        def unchanged(response, status, code):
            expect(response, status, gate(code))
            expect(client.read(), 200, EMPTY)

        profile, origin, csrf = client.profile, client.origin, client.csrf
        for method, path in MUTATIONS:
            unchanged(server.get(path, [JSON], method=method, body=b"{}"), 403, "invalid_csrf")
            unchanged(server.get(path, [profile, origin, INTENT, JSON], method=method, body=b"{}"), 403,
                      "invalid_csrf")
        unchanged(server.get(KEYS, [profile, origin]), 403, "invalid_csrf")
        for headers in ([origin, csrf, INTENT, JSON],
                        ["X-Noko-Profile: other", origin, csrf, INTENT, JSON],
                        [profile, origin, f"X-Riela-CSRF: {client.token}", INTENT, JSON],
                        [profile, origin, csrf, JSON],
                        [profile, origin, csrf, "X-Noko-Settings-Write: true", JSON],
                        [profile, origin, csrf, INTENT, INTENT, JSON],
                        [profile, origin, csrf, INTENT, JSON, "Authorization: Bearer synthetic"],
                        [profile, origin, csrf, INTENT, JSON, "Cookie: a=b"]):
            unchanged(server.get(KEYS, headers, method="POST", body=MISSING), 403, "settings_forbidden")
        unchanged(server.get(KEYS, [profile, csrf]), 403, "settings_forbidden")
        unchanged(server.get(KEYS, client.read_headers(), host="example.test"), 403, "invalid_host")
        unchanged(server.get(KEYS, [profile, "Origin: http://example.test", csrf, INTENT, JSON], method="POST",
                             body=MISSING), 403, "invalid_origin")

        for method, path in (("POST", KEYS + "?a=1"), ("POST", OPEN + "x"), ("GET", OPEN), ("PATCH", KEYS)):
            expect(server.get(path, client.write_headers(), method=method, body=b"{}"), 404, API_404)

        for method, path, body in (
                ("POST", KEYS, b"{}"), ("POST", KEYS, b'{"name":"a","scope":"root"}'),
                ("POST", KEYS, b'{"name":" a","scope":"read"}'), ("POST", KEYS, b'{"name":"a","scope":"read","x":1}'),
                ("POST", KEYS, b'{"name":"a","scope":"read","expiresAt":1}'), ("POST", KEYS, b"\xff"),
                ("PUT", KEYS, b'{"requireClientKey":0}'), ("DELETE", KEYS, b"{}"), ("POST", OPEN, b'{"a":1}'),
                ("POST", OPEN, b"")):
            unchanged(client.call(method, path, body), 400, "invalid_settings_request")
        unchanged(server.get(KEYS, client.read_headers(), body=b"{}"), 400, "invalid_settings_request")

        def send(data):
            with socket.create_connection(("127.0.0.1", server.port), timeout=30) as sock:
                sock.sendall(data)
                return parse(read_all(sock))

        headers = client.write_headers()
        unchanged(send(client.head("POST", KEYS, headers, BODY_MAX + 1)), 413, "body_too_large")
        chunked = client.head("POST", KEYS, [*headers, "Transfer-Encoding: chunked"], None)
        unchanged(send(chunked + b"%x\r\n" % (BODY_MAX + 1)), 413, "body_too_large")

        # Authority is settled before 100 Continue.
        refused = client.head("POST", KEYS, [profile, origin, csrf, JSON, "Expect: 100-continue"], len(MISSING))
        unchanged(send(refused), 403, "settings_forbidden")

        body = b'{"requireClientKey":true}'
        chunks = b"%x\r\n%s\r\n0\r\n\r\n" % (len(body), body)
        expect(send(client.head("PUT", KEYS, [*headers, "Transfer-Encoding: chunked"], None) + chunks), 200,
               compact({"requireClientKey": True, "revision": 0}))
        server.stop()


def ownership(work, binary):
    f = fixture(work, binary, "owner")
    with Server(f, "--port", "0") as first:
        client = Client(first)
        expect(client.read(), 200, EMPTY)
        # A newer publication for another profile ends the first host's authority.
        f.env["NOKO_SETTINGS_PROFILE"] = f.env["NOKO_SETTINGS_WRITE_PROFILE"] = "other"
        with Server(f, "--port", "0", "--profile", "other") as second:
            newer = Client(second, "other")
            expect(client.read(), 403, gate("settings_forbidden"))
            for method, path, body in (("POST", KEYS, MISSING), ("PUT", KEYS, b'{"requireClientKey":false}'),
                                       ("DELETE", KEYS, b'{"id":"a"}'), ("POST", OPEN, b"{}")):
                expect(client.call(method, path, body), 403, gate("settings_forbidden"))
            expect(newer.read(), 200, EMPTY)
            first.stop()
            second.stop()
    # The replaced host changed nothing in its own store.
    f.env["NOKO_SETTINGS_PROFILE"] = f.env["NOKO_SETTINGS_WRITE_PROFILE"] = "default"
    with Server(f, "--port", "0") as server:
        expect(Client(server).read(), 200, EMPTY)
        server.stop()


def damaged(work, binary):
    f = fixture(work, binary, "damaged")
    with Server(f, "--port", "0") as server:
        server.stop()
    (store_dir(f) / "settings.db").write_bytes(b"synthetic bytes that are not a database" * 4)
    result = f.run("serve", "--port", "0")
    check(result.returncode == 1 and not result.stdout, "damaged store accepted")
    check(result.stderr == b"noko serve: error: cannot open the private settings store\n", "store diagnostic")
    check(not f.record.exists(), "refused startup published")


def desktop_owner(work, binary, driver):
    from desktop_owner import Fixture as DesktopFixture

    f = fixture(work, binary, "desktop-and-serve")
    with Server(f, "--port", "0") as server, DesktopFixture(driver, f.root, existing_home=True) as desktop:
        client = Client(server)
        expect(client.read(), 200, EMPTY)
        publication = f.record.read_bytes()
        owner = desktop.race()
        expect(client.read(), 200, EMPTY)
        check(f.record.read_bytes() == publication, "desktop activation altered serve publication")

        conflict = f.run("serve", "--port", str(server.port))
        check(conflict.returncode == 1 and not conflict.stdout, "second HTTP listener accepted")
        check(conflict.stderr == b"noko serve: error: cannot bind the loopback port\n", "HTTP bind refusal")
        expect(client.read(), 200, EMPTY)
        (desktop.scratch / "quit").touch()
        desktop.exit(owner, 0, ["hidden", "open", "joined"])
        check(f.record.read_bytes() == publication, "desktop shutdown retired serve")
        expect(client.read(), 200, EMPTY)
        server.stop()


def main(argv):
    if len(argv) == 5 and argv[1] == "desktop-owner":
        sys.path.append(str(Path(__file__).resolve().parents[1] / "app_shell"))
        desktop_owner(*(Path(p).resolve(strict=True) for p in argv[2:]))
        return
    if len(argv) < 3:
        sys.exit("usage: journey.py WORK NOKO...")
    work = Path(argv[1]).resolve(strict=True)
    for binary in argv[2:]:
        binary = Path(binary).resolve(strict=True)
        for case in (disabled, configuration, read_only, journey, refusals, ownership, damaged):
            case(work, binary)
            print(f"ok {binary.parent.name} {case.__name__}", flush=True)


if __name__ == "__main__":
    main(sys.argv)
