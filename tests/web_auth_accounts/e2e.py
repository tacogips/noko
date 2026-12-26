#!/usr/bin/env python3
"""Real `noko serve` and `noko auth` passkey acceptance over owned loopback.

Usage: e2e.py WORK SIGNER NOKO...

Every user, key and store is synthetic. Keys come from the signer's fixed public
seeds. Tokens stay in memory and no assertion message contains one. One real
ceremony per binary is left pending for its whole lifetime, so the run takes a
little over CEREMONY_TTL seconds. Standard library only.
"""
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

sys.path.append(str(Path(__file__).resolve().parents[1]))
import owned  # noqa: E402

ORIGIN = "http://localhost:8787"
CEREMONY_TTL = 300
SESSION_AGE = 28800
STARTS_PER_MINUTE = 60
ROUTES = ["status", "register/options", "register/finish", "login/options", "login/finish", "logout",
          "device/start", "device/info", "device/poll", "device/cancel"]
TOKEN = re.compile(r"#invitation=([A-Za-z0-9_-]{43})\n")
# The plain line that `noko serve` announces.
URL = re.compile(rb"http://127\.0\.0\.1:([1-9][0-9]{0,4})\n")
START_SECONDS = 60.0


def check(condition, label):
    if not condition:
        raise AssertionError(label)


def mkdir(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


class Fixture:
    def __init__(self, binary, signer, work, name):
        self.binary, self.signer = binary, signer
        self.root = mkdir(work / name)
        self.home = mkdir(self.root / "home")
        tmp = str(mkdir(self.root / "tmp"))
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": tmp, "TMP": tmp, "TEMP": tmp,
                    "XDG_CONFIG_HOME": str(self.root / "config"), "NOKO_WEB_ORIGIN": ORIGIN}
        self.store = self.home / ".noko" / "web-auth"
        self.process = None
        self.port = 0

    def auth(self, *args):
        return subprocess.run([self.binary, "auth", *args], env=self.env, cwd=self.root, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=60)

    def invite(self, name):
        result = self.auth("invite", name)
        found = TOKEN.search(result.stdout.decode())
        check(result.returncode == 0 and found, "invite")
        return found.group(1)

    def start(self, accounts=True):
        """Starts `noko serve` and reads its port under a deadline. A server
        that cannot be used is reaped before this raises. stderr goes to a
        private log, so that a talking server never waits for a reader."""
        extra = ["--auth-root", str(self.store), "--auth-origin", ORIGIN] if accounts else []
        with open(self.root / "serve.stderr", "ab") as log:
            self.process = subprocess.Popen([self.binary, "serve", "--port", "0", *extra], env=self.env, cwd=self.root,
                                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=log)

        def port(process):
            line = owned.read_line(process.stdout, START_SECONDS)
            found = URL.fullmatch(line)
            if found is None or int(found.group(1)) > 65535:
                raise owned.NotReady("not a loopback URL", line)
            return int(found.group(1))

        try:
            self.port = owned.started(self.process, port)
        except BaseException:
            # It was reaped and closed.
            self.process = None
            raise

    def stop(self):
        """Ends the server, closes its pipe and collects it. Safe to repeat."""
        if self.process is None:
            return
        [ended] = owned.reap([self.process], grace=30.0)
        self.process = None
        if ended.errors:
            raise owned.RaceFailed(f"server cleanup failed: {ended.errors}")

    def request(self, method, route, body=None, cookie=None, origin=ORIGIN, content="application/json"):
        headers = {}
        if method == "POST":
            if origin is not None:
                headers["Origin"] = origin
            if content is not None:
                headers["Content-Type"] = content
        if cookie is not None:
            headers["Cookie"] = cookie
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=60)
        try:
            data = body if body is None or isinstance(body, (bytes, str)) else json.dumps(body)
            connection.request(method, "/api/v1/auth/" + route, body=data, headers=headers)
            response = connection.getresponse()
            raw = response.read()
            return response.status, json.loads(raw), response.headers
        finally:
            connection.close()

    def sign(self, mode, alg, seed, challenge, ceremony, counter, last):
        result = subprocess.run([self.signer, mode, alg, str(seed), ORIGIN, challenge, ceremony, str(counter), last],
                                env=self.env, cwd=self.root, stdin=subprocess.DEVNULL, capture_output=True,
                                timeout=60)
        check(result.returncode == 0, "signer")
        return result.stdout.decode()


def error(reply, status, code, label):
    check(reply[0] == status, f"{label}: status {reply[0]}")
    check(reply[1] == {"error": {"code": code, "message": code}}, f"{label}: body")


def session_cookie(reply, label):
    check(reply[0] == 200, f"{label}: status {reply[0]}")
    value = reply[2].get("Set-Cookie", "")
    found = re.fullmatch(r"noko_session=([A-Za-z0-9_-]{43}); Path=/; HttpOnly; SameSite=Strict; Max-Age="
                         + str(SESSION_AGE), value)
    check(found, f"{label}: cookie attributes")
    check(reply[2].get("Cache-Control") == "no-store", f"{label}: cache")
    return "noko_session=" + found.group(1)


def status_is(f, cookie, user, label):
    reply = f.request("GET", "status", cookie=cookie)
    check(reply[0] == 200, f"{label}: status {reply[0]}")
    check(reply[1] == {"method": "passkey", "origin": ORIGIN,
                       "status": "signed-in" if user else "signed-out", "user": user}, f"{label}: body")


def unconfigured(f):
    f.start(accounts=False)
    try:
        for route in ROUTES:
            method = "GET" if route == "status" else "POST"
            # Without the opt-in the shared admission still refuses browser
            # writes that carry an Origin, so none is sent here.
            error(f.request(method, route, body={} if method == "POST" else None, origin=None), 503,
                  "service_unavailable", f"unconfigured {route}")
        check(f.request("GET", "nothing")[0] == 404, "unknown auth path")
    finally:
        f.stop()


def records_of(stored, name):
    rows = [row for row in json.loads(stored.read_text())["users"] if row["name"] == name]
    check(len(rows) == 1, "stored user")
    return rows[0]["credentials"]


def login_request(f, alg, seed, user_id, counter):
    status, body, _ = f.request("POST", "login/options", body={})
    check(status == 200, "login options")
    public = body["publicKey"]
    check(public["rpId"] == "localhost" and public["allowCredentials"] == []
          and public["userVerification"] == "required" and public["timeout"] == CEREMONY_TTL * 1000, "login shape")
    return f.sign("login", alg, seed, public["challenge"], body["ceremonyID"], counter, user_id)


def login(f, alg, seed, user_id, counter):
    request = login_request(f, alg, seed, user_id, counter)
    return f.request("POST", "login/finish", body=request), request


def lifecycle(f, alg, seed):
    token = f.invite("ada")
    status_is(f, None, None, "no cookie")
    status_is(f, "noko_session=short", None, "invalid cookie")
    status_is(f, "noko_session=" + "A" * 43 + "; noko_session=" + "A" * 43, None, "duplicate cookie")
    error(f.request("POST", "register/options", body={"invitation": token}, origin=None), 403, "invalid_origin", "origin")
    error(f.request("POST", "register/options", body={"invitation": token}, content="text/plain"), 415,
          "json_content_type_required", "content type")
    error(f.request("GET", "logout"), 405, "method_not_allowed", "method")
    error(f.request("POST", "device/start", body={}), 503, "service_unavailable", "device")
    error(f.request("POST", "login/options", body={"deviceID": "d"}), 503, "service_unavailable", "device login")
    error(f.request("POST", "register/options", body={"invitation": token, "extra": 1}), 400, "invalid_request",
          "unknown field")
    error(f.request("POST", "register/options", body={"invitation": "A" * 43}), 401, "unauthorized",
          "unknown invitation")

    status, body, _ = f.request("POST", "register/options", body={"invitation": token})
    check(status == 200 and body["excludeCredentials"] == [], "register options")
    public = body["publicKey"]
    check(public["rp"] == {"id": "localhost", "name": "Noko"} and public["attestation"] == "none"
          and [row["alg"] for row in public["pubKeyCredParams"]] == [-7, -8]
          and public["authenticatorSelection"]["userVerification"] == "required", "register shape")
    user_id = public["user"]["id"]
    request = f.sign("register", alg, seed, public["challenge"], body["ceremonyID"], 1, "none")
    credential = json.loads(request)["credential"]["id"]
    reply = f.request("POST", "register/finish", body=request)
    cookie = session_cookie(reply, "register finish")
    check(reply[1] == {"user": "ada"}, "register user")
    error(f.request("POST", "register/finish", body=request), 410, "expired", "consumed ceremony")
    status_is(f, cookie, "ada", "registered")

    reply = f.request("POST", "logout", body={}, cookie=cookie)
    check(reply[0] == 200 and reply[1] == {"status": "signed-out"}, "logout")
    check(reply[2].get("Set-Cookie") == "noko_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0", "cleared")
    status_is(f, cookie, None, "after logout")

    reply, _ = login(f, alg, seed, user_id, 2)
    cookie = session_cookie(reply, "login finish")
    status_is(f, cookie, "ada", "signed in")
    error(login(f, alg, seed, user_id, 2)[0], 401, "unauthorized", "stalled counter")

    stored = f.store / "credentials.json"
    result = f.auth("revoke-key", "AAAAAAAAAAAAAAAAAAAAAA")
    check(result.returncode == 1 and result.stderr == b"noko auth: passkey user or credential not found\n",
          "unknown credential")
    result = f.auth("revoke-key", "--", credential)
    check(result.returncode == 0 and not result.stdout and not result.stderr, "revoke")
    # Users keep invitation order, so "ada" is not the first stored row.
    records = records_of(stored, "ada")
    check(len(records) == 1 and records[0]["revoked"] is True and records[0]["signCount"] == 2, "stored revocation")
    before = (stored.stat().st_ino, stored.read_bytes())
    check(f.auth("revoke-key", "--", credential).returncode == 0, "repeated revoke")
    check((stored.stat().st_ino, stored.read_bytes()) == before, "repeat wrote")
    status_is(f, cookie, None, "stale session")
    error(login(f, alg, seed, user_id, 3)[0], 401, "unauthorized", "revoked login")
    check((f.store / "sessions.db").stat().st_mode & 0o777 == 0o600, "session database mode")
    check(cookie.split("=", 1)[1].encode() not in (f.store / "sessions.db").read_bytes(), "plaintext token")


def pend(f, alg, seed):
    """A registration that stays unfinished until its ceremony has expired."""
    token = f.invite("late")
    status, body, _ = f.request("POST", "register/options", body={"invitation": token})
    check(status == 200, "pending options")
    started = time.monotonic()
    return started, f.sign("register", alg, seed, body["publicKey"]["challenge"], body["ceremonyID"], 1, "none")


def usage(f):
    """Refused opt-in spellings are usage errors that never publish a listener."""
    root, origin = ["--auth-root", str(f.store)], ["--auth-origin", ORIGIN]
    refused = [root, origin, root + root + origin, root + origin + origin, ["--auth-root", "relative", *origin],
               [*root, "--auth-origin", "http://example.test"], ["status", *root, *origin]]
    for index, extra in enumerate(refused):
        result = subprocess.run([f.binary, "serve", "--port", "0", *extra], env=f.env, cwd=f.root,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        check(result.returncode == 2 and not result.stdout, f"usage case {index}")
    check(not f.store.exists(), "a usage error created the store")


def recovery(f, alg, seed):
    """Sessions and revocation survive a restart, pending ceremonies do not."""
    token = f.invite("grace")
    status, body, _ = f.request("POST", "register/options", body={"invitation": token})
    check(status == 200, "recovery options")
    user_id = body["publicKey"]["user"]["id"]
    request = f.sign("register", alg, seed, body["publicKey"]["challenge"], body["ceremonyID"], 1, "none")
    credential = json.loads(request)["credential"]["id"]
    cookie = session_cookie(f.request("POST", "register/finish", body=request), "recovery register")
    held = login_request(f, alg, seed, user_id, 2)
    f.stop()
    f.start()
    status_is(f, cookie, "grace", "session after restart")
    error(f.request("POST", "login/finish", body=held), 410, "expired", "ceremony after restart")
    fresh = session_cookie(login(f, alg, seed, user_id, 2)[0], "login after restart")
    check(f.auth("revoke-key", "--", credential).returncode == 0, "recovery revoke")
    f.stop()
    f.start()
    for held_cookie in (cookie, fresh):
        status_is(f, held_cookie, None, "revoked after restart")
    error(login(f, alg, seed, user_id, 3)[0], 401, "unauthorized", "revoked login after restart")


def rate_limit(f):
    """A restarted server admits exactly one window of ceremony starts."""
    f.stop()
    f.start()
    for _ in range(STARTS_PER_MINUTE):
        check(f.request("POST", "login/options", body={})[0] == 200, "start within the limit")
    error(f.request("POST", "login/options", body={}), 429, "capacity", "start over the limit")


def unreadable_store(f):
    """An unsupported credential record refuses both commands without a write."""
    f.stop()
    stored = f.store / "credentials.json"
    text = stored.read_text()
    marker = '"credentials":[{'
    check(marker in text, "stored credential")
    stored.write_text(text.replace(marker, marker + '"unsupported":true,', 1))
    before = stored.read_bytes()
    result = f.auth("revoke-key", "AAAAAAAAAAAAAAAAAAAAAA")
    check(result.returncode == 1 and result.stderr == b"noko auth: passkey store unavailable\n", "refused revoke")
    result = subprocess.run([f.binary, "serve", "--port", "0", "--auth-root", str(f.store), "--auth-origin", ORIGIN],
                            env=f.env, cwd=f.root, stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
    check(result.returncode == 1 and not result.stdout
          and result.stderr == b"noko serve: error: cannot open the passkey store\n", "refused serve")
    check(stored.read_bytes() == before, "refused store changed")


def stop_all(fixtures):
    """Stops every server, whatever the others do, then reports what failed."""
    errors = []
    for f in fixtures:
        owned.guarded(errors, f.root.name, f.stop)
    if errors:
        raise owned.RaceFailed("; ".join(errors))


def main():
    work, signer, *binaries = sys.argv[1:]
    work = Path(work).resolve(strict=True)
    check(binaries, "a noko binary is required")
    cases = []
    for index, binary in enumerate(binaries):
        for alg, seed in (("es256", 3), ("ed25519", 5)):
            cases.append((Fixture(binary, signer, work, f"case-{index}-{alg}"), alg, seed))
    try:
        pending = []
        for f, alg, seed in cases:
            usage(f)
            unconfigured(f)
            f.start()
            pending.append((f, *pend(f, alg, seed + 20)))
            lifecycle(f, alg, seed)
            print("ok lifecycle", f.root.name, flush=True)
        for f, started, request in pending:
            time.sleep(max(0.0, started + CEREMONY_TTL + 1 - time.monotonic()))
            error(f.request("POST", "register/finish", body=request), 410, "expired", "expired ceremony")
            print("ok expiry", f.root.name, flush=True)
        for f, alg, seed in cases:
            recovery(f, alg, seed + 40)
            rate_limit(f)
            unreadable_store(f)
            print("ok recovery", f.root.name, flush=True)
    finally:
        stop_all([f for f, _, _ in cases])


if __name__ == "__main__":
    main()
