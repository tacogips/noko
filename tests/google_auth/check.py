"""Gate for Google sign-in (docs/migration/noko-google-auth.md, section 9).

usage: check.py model <replay> <dir>
       check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Python plays the browser and Google and is the authority for what was sent.
Expected values are written by hand from the design, RFC 6749 and RFC 7636.
Every secret starts with "canary-"; none may reach output or a file other than
the credential record and the user's own client file. The state and verifier of
a sign-in may appear only where the design allows the URL. The TLS servers
listen on 127.0.0.1 only and no browser is started.
"""
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import select as select_ready
import signal
import socket
import subprocess
import sys
import threading
import time
from urllib.parse import parse_qsl, quote, urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from evidence import (Mismatch, arguments, collect, credit, equal, form_pairs, hand, private_ended,  # noqa: E402
                      report, require, run_suite, same, select, self_test, teardown)
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

GOOGLE, GMAIL = "oauth2.googleapis.com", "gmail.googleapis.com"
PROCESS_LIMIT = 1800
SECRET_LIMIT = 16 * 1024  # odin/connectors/secret, MAX_BYTES
URL_LIMIT = 32 * 1024  # odin/connectors/google, the longest URL it builds
P = "https://www.googleapis.com/auth/"
GMAIL_SCOPE = P + "gmail.readonly"
DOCS_SCOPE = P + "documents.readonly"
CALENDAR_SCOPES = [P + "calendar.events.readonly", P + "calendar.calendarlist.readonly", P + "calendar.freebusy"]
CLIENT_SECRET = "canary-client-secret"
CLIENT_ID = "fixture-id.apps.googleusercontent.test"
CODE = "canary-code-1"
SECRETS = {"access": "canary-access-0", "refresh": "canary-refresh-0", "client_private": CLIENT_SECRET}
BEARER = "Bearer " + SECRETS["access"]
REVOKE_FORM = [("token", SECRETS["refresh"])]
REFRESH_FORM = [("grant_type", "refresh_token"), ("refresh_token", SECRETS["refresh"]), ("client_id", "fixture-client"),
                ("client_secret", CLIENT_SECRET)]
# What the exchange of grants() stores: access, refresh and client secret.
EXCHANGED = ("canary-access-1", "canary-refresh-1", CLIENT_SECRET)
PAGE = (b'<!doctype html><meta charset="utf-8"><title>noko</title><p>noko received the answer. '
        b'Return to the terminal for the result.</p><script>history.replaceState(null,"","/")</script>')
LOOPBACK_URL = re.compile(r"http://127\.0\.0\.1:(\d+)/")


def left_alone(c, account, expected, label):
    """The record of the account is byte for byte what it was."""
    same(c.record_path(account).read_bytes(), expected.encode(), label)


def joined(*scopes):
    """The stored and requested form: sorted, separated by spaces."""
    return " ".join(sorted(set(scopes)))


def wait_for(check, what, limit=120):
    end = time.monotonic() + limit
    while not check():
        require(time.monotonic() < end, "timed out waiting for " + what)
        time.sleep(0.01)


def refused(port, address="127.0.0.1"):
    try:
        with socket.create_connection((address, port), timeout=5):
            return False
    except ConnectionRefusedError:
        return True


def visit(port, query, path="/", method="GET"):
    """One browser request; returns (status, headers, body)."""
    target = path + ("?" + query if query is not None else "")
    with socket.create_connection(("127.0.0.1", port), timeout=60) as conn:
        conn.sendall(f"{method} {target} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode())
        data = b""
        while True:
            got = conn.recv(65536)
            if not got:
                break
            data += got
    head, _, body = data.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    headers = dict(line.split(": ", 1) for line in lines[1:])
    return int(lines[0].split()[1]), headers, body


class Url:
    def __init__(self, text):
        self.text = text
        parts = urlsplit(text)
        self.base = f"{parts.scheme}://{parts.netloc}{parts.path}"
        self.pairs = parse_qsl(parts.query, strict_parsing=True)
        self.params = dict(self.pairs)
        redirect = urlsplit(self.params["redirect_uri"])
        self.port, self.path = redirect.port, redirect.path
        self.state = self.params["state"]

    def answer(self, code=CODE, state=None, **extra):
        query = f"state={state or self.state}&code={code}"
        return visit(self.port, query, self.path)

    def scopes(self):
        return self.params["scope"].split(" ")


class Run:
    def __init__(self, driver, noko, directory):
        self.driver, self.noko = Path(driver).resolve(), Path(noko).resolve()
        self.dir = Path(directory).resolve()
        self.dir.mkdir(parents=True, mode=0o700, exist_ok=False)
        self.pki = {}
        for name in (GOOGLE, GMAIL):
            home = self.dir / ("pki-" + name)
            home.mkdir(mode=0o700)
            self.pki[name] = Pki.generate(home, domain=name)


class Case:
    def __init__(self, run, name):
        self.run, self.name = run, name
        self.dir = run.dir / name
        self.dir.mkdir(mode=0o700)
        self.store = self.dir / "store"
        self.client = self.dir / "client.json"
        self.write_client(self.client)
        self.calls = 0
        self.output = b""
        self.states, self.verifiers = set(), set()
        # Set by a server thread that refused a token request, for the case thread.
        self.refused_form = threading.Event()
        self.exempt = {self.client}
        self.processes = []
        self.servers = []
        # What the fake Google answers to /token and /revoke.
        self.token = lambda request: reply(500)
        self.revoke = lambda request: reply(500)
        self.google = self.serve(GOOGLE, self.answer_google)

    def write_client(self, path, mode=0o600):
        path.write_text(json.dumps({"installed": {
            "client_id": CLIENT_ID, "client_secret": CLIENT_SECRET,
            "auth_uri": "https://accounts.google.com/o/oauth2/auth",
            "token_uri": "https://oauth2.googleapis.com/token",
            "redirect_uris": ["http://localhost"]}}))
        path.chmod(mode)

    def serve(self, host, script, leaf="good"):
        server = Server(*self.run.pki[host].leaves[leaf], script=script)
        self.servers.append((host, server))
        return server

    def answer_google(self, request):
        return (self.token if request["path"] == "/token" else self.revoke)(request)

    def close(self):
        teardown(self.processes, [server for _, server in self.servers], PROCESS_LIMIT)

    def environment(self, home=None):
        return {"HOME": str(home or self.dir), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin"}

    def start(self, operation, secrets=None, gmail=None, server=None, **values):
        self.calls += 1
        api = server or self.google
        grants = [{"host": GOOGLE, "port": api.port}]
        if gmail:
            grants.append({"host": GMAIL, "port": gmail.port})
        base = {"root": str(self.store), "roots": [str(p.ca_pem) for p in self.run.pki.values()], "grants": grants,
                "account": "google-personal", "client_file": str(self.client)}
        base.update(values)
        path = self.dir / f"config-{self.calls}.json"
        path.write_text(json.dumps(base))
        payload = json.dumps(secrets).encode() if secrets else None  # fails before there is a child
        process = subprocess.Popen([str(self.run.driver), operation, str(path)], cwd=self.dir, env=self.environment(),
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return hand(self.processes, process, payload)

    def finish(self, process, code=0, killed=False):
        """code None leaves the status to the case. killed says that the case
        sent SIGKILL itself."""
        out, err = collect(self.processes, process, PROCESS_LIMIT)
        self.output += out + err
        self.code = process.returncode
        self.require_forms()
        # Before the status or the output can be judged or credited.
        if not (killed and self.code == -signal.SIGKILL):
            private_ended(self.code, err, code)
        if code is not None:
            require(self.code == code, "exit")
        return private_text(out), private_text(err)

    def ended_early(self, process, label):
        """The driver ended before what the case waits for. It is collected once
        and its ending judged first: a signal or its refusal to start observes
        nothing; an ordinary end without the event fails at label."""
        out, err = collect(self.processes, process, PROCESS_LIMIT)
        self.output += out + err
        private_ended(process.returncode, err)
        require(False, label)

    def require_forms(self):
        require(not self.refused_form.is_set(), "token form")

    def marker(self, hold):
        return Path(str(hold) + ".exchanged")

    def exchanged(self, hold):
        """Waits for the driver to hold exchanged tokens. A refused grant never
        gets there, so it ends the wait."""
        marker = self.marker(hold)

        def done():
            self.require_forms()
            return marker.exists()
        wait_for(done, "the exchange")

    def cli(self, *args, code=0, **values):
        return self.finish(self.start("cli", args=["auth", *args], **values), code)

    def put(self, scopes, account="google-personal", state="active", expires_at=None):
        self.finish(self.start("put", SECRETS, account=account, scopes=joined(*scopes), state=state,
                               expires_at=int(time.time()) + 3600 if expires_at is None else expires_at))

    def run_logout(self, account="google-personal"):
        """Removes the record if there is one, as logout does."""
        if self.record_path(account).exists():
            self.cli("logout", "--account", account, account=account)

    def lease(self, need, account="google-personal", **values):
        out, _ = self.finish(self.start("lease", need=need, account=account, **values))
        return json.loads(out)

    def record_path(self, account="google-personal"):
        return self.store / "google" / f"{account}.cred"

    def record(self, account="google-personal"):
        path = self.record_path(account)
        if not path.exists():
            return None
        lines = path.read_text().split("\n")
        return dict(line.split(" ", 1) for line in lines if " " in line)

    def summary(self, account="google-personal"):
        r = self.record(account)
        return r and (r["state"], int(r["generation"]), r["scopes"])

    def url(self, path, process):
        def ready():
            # The end is looked at first: the URL is written before it.
            if process.poll() is not None and not path.exists():
                self.ended_early(process, "the driver ended without a URL")
            return path.exists()
        wait_for(ready, "the URL")
        url = Url(path.read_text())
        self.states.add(url.state)
        self.exempt.add(path)
        return url

    def begin(self, *args, operation="cli", **values):
        """Starts a sign-in and returns (process, URL)."""
        path = self.dir / f"url-{self.calls + 1}"
        process = self.start(operation, args=["auth", "login", *args], url_file=str(path), **values)
        return process, self.url(path, process)

    def grants(self, url, *scopes):
        """Sets the token answer; without scopes Google grants what was asked."""
        granted = " ".join(scopes) if scopes else url.params["scope"]

        def token(request):
            try:
                sent = form_pairs(request["body"], "token form")
            except Mismatch:
                # No token. The case thread raises the label; the error, the
                # request and its fields go no further.
                self.refused_form.set()
                return reply(400)
            # Every verifier, also a repeated one, for the scan.
            self.verifiers.update(value for key, value in sent if key == "code_verifier")
            return reply(body=json.dumps({"access_token": "canary-access-1", "refresh_token": "canary-refresh-1",
                                          "expires_in": 3599, "scope": granted, "token_type": "Bearer"}).encode())
        self.token = token

    def sign_in(self, *args, grant=(), code=0, **values):
        process, url = self.begin(*args, **values)
        self.grants(url, *grant)
        url.answer()
        out, err = self.finish(process, code)
        return url, out, err

    def scan(self):
        needles = [b"canary-"]
        everything = self.output
        for path in self.dir.rglob("*"):
            if path.is_file() and path.suffix != ".cred" and path not in self.exempt:
                everything += path.read_bytes()
        for needle in needles + [v.encode() for v in self.verifiers if v]:
            require(needle not in everything, "a secret reached output or a file")
        for state in self.states:
            require(state.encode() not in everything, "the state reached output or a file")


# What a program under test wrote can hold the state of a sign-in, so these
# fail at fixed labels and quote none of it.

def exit_is(got, want):
    """A signal observes nothing; another status is a mismatch."""
    private_ended(got, b"", want)
    require(got == want, "exit")


def private_text(data):
    """data as strict UTF-8; the decoder's error would quote a byte of it."""
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        raise Mismatch("output is not text") from None


def error_of(err):
    lines = [x for x in err.splitlines() if x.startswith('{"error"')]
    require(len(lines) == 1, "one error line")
    try:
        return json.loads(lines[0])["error"]
    except (ValueError, KeyError):
        raise Mismatch("error line") from None


def timeout_wording(err):
    require("in time" in error_of(err)["message"], "timeout wording")


def shipped_run(c, env, args, code, *, command="google"):
    """One run of the shipped noko that ends by itself."""
    result = subprocess.run([str(c.run.noko), command, *args], cwd=c.dir, env=env, stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=PROCESS_LIMIT)
    c.output += result.stdout + result.stderr
    exit_is(result.returncode, code)
    return private_text(result.stdout), private_text(result.stderr)


def ended_sign_in(c, process, url, code):
    """The end of a sign-in of the shipped noko, whose URL line was read."""
    out, err = collect(c.processes, process, PROCESS_LIMIT)
    exit_is(process.returncode, code)
    require(url.state.encode() not in out + err, "the state was printed again")
    c.output += out + err
    require(refused(url.port), "listener after the end")
    return private_text(err)


# Cases.

def code_form(body, redirect):
    """Compares the body of the code exchange and returns its verifier, which
    only the client knows."""
    form = form_pairs(body, "form")
    verifier = dict(form).get("code_verifier", "")
    same(form, [("grant_type", "authorization_code"), ("code", CODE), ("client_id", CLIENT_ID),
                ("client_secret", CLIENT_SECRET), ("redirect_uri", redirect), ("code_verifier", verifier)], "form")
    return verifier


def sign_in(c):
    process, url = c.begin()
    equal(url.base, "https://accounts.google.com/o/oauth2/v2/auth", "authorization endpoint")
    equal([k for k, _ in url.pairs], ["client_id", "redirect_uri", "response_type", "scope", "access_type", "prompt",
                                      "state", "code_challenge", "code_challenge_method"], "parameters")
    equal(url.params["client_id"], CLIENT_ID, "client id")
    equal(url.params["redirect_uri"], f"http://127.0.0.1:{url.port}/", "redirect")
    equal((url.params["response_type"], url.params["access_type"], url.params["prompt"],
           url.params["code_challenge_method"]), ("code", "offline", "consent select_account", "S256"), "fixed values")
    wanted = joined(GMAIL_SCOPE, DOCS_SCOPE, *CALENDAR_SCOPES)
    equal(url.params["scope"], wanted, "default scopes")
    require("+" not in urlsplit(url.text).query, "a space is %20")
    require(re.fullmatch(r"[A-Za-z0-9_-]{43}", url.state) and re.fullmatch(r"[A-Za-z0-9_-]{43}", url.params["code_challenge"]),
            "state and challenge shape")
    c.grants(url)
    status, headers, body = url.answer()
    equal((status, body), (200, PAGE), "page")
    script = re.search(rb"<script>(.*)</script>", PAGE).group(1)
    digest = base64.b64encode(hashlib.sha256(script).digest()).decode()
    equal(headers, {"Content-Type": "text/html; charset=utf-8", "Content-Length": str(len(PAGE)),
                    "Connection": "close", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer",
                    "Content-Security-Policy": f"default-src 'none'; script-src 'sha256-{digest}'"}, "headers")
    before = int(time.time())
    out, err = c.finish(process)
    equal(len(c.google.requests), 1, "one POST")
    request = c.google.requests[0]
    equal((request["method"], request["path"]), ("POST", "/token"), "token request")
    equal(c.google.header_values("content-type"), [["application/x-www-form-urlencoded"]], "content type")
    equal(c.google.header_values("accept"), [["application/json"]], "accept")
    same(c.google.header_values("authorization"), [[]], "no header credential")
    verifier = code_form(request["body"], url.params["redirect_uri"])
    require(re.fullmatch(r"[A-Za-z0-9_-]{43}", verifier) and verifier != url.state, "verifier shape")
    computed = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    equal(url.params["code_challenge"], computed, "challenge")
    result = json.loads(out)
    require(before + 3500 <= result.pop("expiresAt") <= before + 3700, "expiry")
    equal(result, {"status": "ok", "account": "google-personal",
                   "services": ["calendar:reader", "docs:reader", "gmail:reader"], "missing": []}, "result")
    equal(c.record_path().stat().st_mode & 0o7777, 0o600, "record mode")
    equal(c.summary(), ("active", 1, wanted), "record")
    r = c.record()
    same((r["access"], r["refresh"], r["client-private"]), EXCHANGED, "tokens")


def add_service(c):
    c.sign_in("--account", "work", "--service", "gmail", account="work")
    url, out, _ = c.sign_in("--account", "work", "--service", "docs", account="work")
    equal(url.params["scope"], joined(GMAIL_SCOPE, DOCS_SCOPE), "union")
    equal(json.loads(out)["services"], ["docs:reader", "gmail:reader"], "services")
    equal(c.summary("work"), ("active", 2, joined(GMAIL_SCOPE, DOCS_SCOPE)), "record")
    equal(sorted(p.name for p in (c.store / "google").glob("*.cred")), ["work.cred"], "one record")


def wrong_state(c):
    process, url = c.begin()
    c.grants(url)
    other = url.state[:-1] + ("A" if url.state[-1] != "A" else "B")
    for label, query in (("wrong", "state=" + "x" * 43 + "&code=" + CODE), ("missing", "code=" + CODE),
                         ("one byte", f"state={other}&code={CODE}")):
        status = visit(url.port, query)[0]
        if label == "wrong":
            credit(status == 400, {"wrong_state/other-state/accepted": lambda: status == 200}, "a wrong state")
        equal(status, 400, label + " state")
    same(c.google.requests, [], "no POST")
    equal(url.answer()[0], 200, "the right answer still works")
    c.finish(process)
    equal(len(c.google.requests), 1, "one POST")


def second_answer(c):
    process, url = c.begin()
    c.grants(url)
    slow = c.token
    c.token = lambda request: {**slow(request), "delay": 2}
    equal(url.answer()[0], 200, "first")
    wait_for(lambda: c.google.requests, "the exchange")
    require(refused(url.port), "a second answer found a listener")
    c.finish(process)
    equal(len(c.google.requests), 1, "one POST")


def loopback_only(c):
    process, url = c.begin()
    listed = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(process.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"],
                            capture_output=True, text=True, timeout=PROCESS_LIMIT).stdout
    equal([x for x in listed.splitlines() if x.startswith("n")], [f"n127.0.0.1:{url.port}"], "listeners")
    # A connected datagram socket sends nothing and names the outward address.
    address = None
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        try:
            probe.connect(("10.255.255.255", 1))
            address = probe.getsockname()[0]
        except OSError:
            pass
    if address and not address.startswith("127."):
        require(refused(url.port, address), "reachable from " + address)
    else:
        print("skipped: no address other than loopback", flush=True)
    process.kill()
    c.finish(process, None, killed=True)


def timeout_and_cancel(c):
    started = time.monotonic()
    process, url = c.begin("--timeout", "1")
    seen = time.monotonic()
    _, err = c.finish(process, 5)
    require(time.monotonic() - started >= 1 and time.monotonic() - seen <= 5, "timeout duration")
    same(error_of(err)["message"], "No answer arrived from the browser in time.", "timeout")
    require(refused(url.port), "listener after a timeout")

    process, url = c.begin(cancel_ms=500)
    seen = time.monotonic()
    _, err = c.finish(process, 130)
    require(time.monotonic() - seen <= 2.5, "cancel duration")
    same(error_of(err)["code"], "CANCELLED", "cancel")
    require(refused(url.port), "listener after a cancel")
    same((c.google.requests, c.record()), ([], None), "no POST, no record")


def slow_connections(c):
    process, url = c.begin()
    c.grants(url)
    idle = [socket.create_connection(("127.0.0.1", url.port), timeout=60) for _ in range(20)]
    equal(url.answer()[0], 200, "answer beside 20 idle connections")
    c.finish(process)
    for conn in idle:
        conn.close()
    process, url = c.begin()
    for n in range(32):
        equal(visit(url.port, None, url.path)[0], 400, f"bad answer {n}")
    _, err = c.finish(process, 5)
    require("Too many wrong answers" in error_of(err)["message"], "too many")
    require(refused(url.port), "listener after 32 bad answers")


def denied(c):
    c.put([GMAIL_SCOPE])
    before = c.record_path().read_bytes()
    process, url = c.begin()
    status, _, body = visit(url.port, f"state={url.state}&error=access_denied", url.path)
    equal((status, body), (200, PAGE), "the same page")
    _, err = c.finish(process, 4)
    same(error_of(err), {"code": "AUTH_REQUIRED", "message": "The sign-in was refused in the browser."}, "denied")
    same((c.google.requests, c.record_path().read_bytes()), ([], before), "no POST, record unchanged")


def partial_grant(c):
    gmail, docs = [GMAIL_SCOPE], [DOCS_SCOPE]
    rows = [("docs, Gmail only", gmail, ["--service", "docs"], gmail, ["docs:reader"]),
            ("docs, Docs only", gmail, ["--service", "docs"], docs, ["gmail:reader"]),
            ("no service, Gmail only", gmail + docs, [], gmail, ["docs:reader"])]
    for n, (label, held, args, granted, missing) in enumerate(rows):
        account = f"row{n}"
        c.put(held, account=account)
        _, out, err = c.sign_in("--account", account, *args, grant=granted, code=None, account=account)
        result = json.loads(out)
        if n == 0:
            credit(c.code == 6, {"partial_grant/docs-refused/stored-as-asked": lambda: c.code == 0
                   and (result["status"], result["missing"]) == ("ok", [])
                   and c.summary(account) == ("active", 2, joined(*held, DOCS_SCOPE))}, label + ": partial")
        exit_is(c.code, 6)
        same((result["status"], result["missing"]), ("partial", missing), label + ": result")
        equal(c.summary(account), ("active", 2, joined(*granted)), label + ": record")
        require(f"noko google auth login --account {account} --service {missing[0]}" in err, label + ": advice")
    _, out, _ = c.sign_in("--account", "first", grant=gmail, code=6, account="first")
    same(json.loads(out)["missing"], ["calendar:reader", "docs:reader"], "first sign-in")
    equal(c.summary("first"), ("active", 1, joined(*gmail)), "first sign-in: record")


def sign_in_again(c):
    held = joined(GMAIL_SCOPE, DOCS_SCOPE)
    for account, state, generation in (("live", "active", 1), ("gone", "rejected", 2)):
        c.put(held.split(), account=account, state=state)
        equal(c.summary(account), (state, generation, held), "prepared")
        url, out, _ = c.sign_in("--account", account, account=account)
        equal(url.params["scope"], held, state + ": exactly the stored scopes")
        equal(json.loads(out)["missing"], [], state)
        equal(c.summary(account), ("active", generation + 1, held), state + ": record")


def nothing_granted(c):
    c.put([GMAIL_SCOPE])
    before = c.record_path().read_bytes()
    for label, granted in (("empty", [""]), ("unrequested", ["openid"])):
        _, _, err = c.sign_in("--service", "docs", grant=granted, code=4)
        same(error_of(err)["message"], "Google granted none of the requested services. Nothing was changed.",
             label + ": message")
        same(c.record_path().read_bytes(), before, label + ": record")


def crash_before_store(c):
    c.put([GMAIL_SCOPE])
    before = c.record_path().read_bytes()
    process, url = c.begin("--service", "docs")
    c.grants(url)
    slow = c.token
    c.token = lambda request: {**slow(request), "delay": 5}
    url.answer()
    wait_for(lambda: c.google.requests, "the exchange")
    process.kill()
    c.finish(process, None, killed=True)
    same(c.record_path().read_bytes(), before, "killed during the exchange")

    hold = c.dir / "hold"
    process, url = c.begin("--service", "docs", operation="hold", hold=str(hold))
    c.grants(url)
    url.answer()
    c.exchanged(hold)
    process.kill()
    c.finish(process, None, killed=True)
    same(c.record_path().read_bytes(), before, "killed before the store")
    c.sign_in("--service", "docs")
    equal(c.summary(), ("active", 2, joined(GMAIL_SCOPE, DOCS_SCOPE)), "the next sign-in")
    bounded_hold(c)


def held_sign_in(c, service, name, tokens=None):
    hold = c.dir / name
    process, url = c.begin("--service", service, operation="hold", hold=str(hold))
    c.grants(url)
    if tokens:
        body = {"access_token": f"canary-access-{tokens}", "refresh_token": f"canary-refresh-{tokens}",
                "expires_in": 3599, "scope": url.params["scope"], "token_type": "Bearer"}
        records = c.token

        def token(request):
            answer = records(request)  # compares the form and keeps the verifier
            if answer["status"] != 200:
                return answer
            return reply(body=json.dumps(body).encode())
        c.token = token
    url.answer()
    c.exchanged(hold)
    return process, hold


def bounded_hold(c):
    """The hold ends with the release: without one nothing is stored, and a
    release first seen by the look at the limit stores once. The driver scripts
    its clock and its wait, and refuses any other number of looks than two."""
    c.run_logout()  # so that the put below is generation 1
    c.put([GMAIL_SCOPE])
    before = c.record_path().read_bytes()

    def scripted(name, script, code):
        hold = c.dir / name
        require(not hold.exists() and not c.marker(hold).exists(), script + ": a marker was there")
        process, url = c.begin("--service", "docs", operation="hold", hold=str(hold), hold_ms=200, hold_script=script)
        c.grants(url)
        url.answer()
        out, err = c.finish(process, code)
        require(c.marker(hold).exists(), script + ": no exchange")
        return out, err

    out, err = scripted("never", "never", 2)
    require(out == "" and "driver: the hold was never released" in err.split("\n"), "expired hold: result")
    same(c.record_path().read_bytes(), before, "expired hold: record")
    out, _ = scripted("at-limit", "release", 0)
    equal(json.loads(out)["status"], "Ok", "released hold")
    equal(c.summary(), ("active", 2, joined(GMAIL_SCOPE, DOCS_SCOPE)), "released hold: record")


def two_sign_ins(c):
    c.put([GMAIL_SCOPE])
    first, first_hold = held_sign_in(c, "docs", "first")
    second, second_hold = held_sign_in(c, "calendar", "second")
    first_hold.write_text("")
    out, _ = c.finish(first)
    equal(json.loads(out)["status"], "Ok", "first")
    second_hold.write_text("")
    out, _ = c.finish(second, None)
    status, after = json.loads(out)["status"], c.summary()
    credit((c.code, status) == (1, "Changed") and after == ("active", 2, joined(GMAIL_SCOPE, DOCS_SCOPE)),
           {"two_sign_ins/second/overwrote": lambda: (c.code, status) == (0, "Ok")
            and after == ("active", 3, joined(GMAIL_SCOPE, *CALENDAR_SCOPES))}, "the first scopes stay")


def reverse_order_sign_ins(c):
    both = joined(GMAIL_SCOPE, DOCS_SCOPE)
    for label, between in (("another sign-in", False), ("logout, then generation 1 again", True)):
        # Without a logout the second sign-in must not change the scopes, so that
        # only the login tells the first one that it is late.
        held = [GMAIL_SCOPE] if between else [GMAIL_SCOPE, DOCS_SCOPE]
        c.run_logout()
        c.put(held)
        first, first_hold = held_sign_in(c, "docs", f"first-{between}", "a")
        if between:
            c.run_logout()
            c.put(held)
        else:
            second, second_hold = held_sign_in(c, "docs", "second", "b")
            second_hold.write_text("")
            out, _ = c.finish(second)
            equal(json.loads(out)["status"], "Ok", label + ": second")
        winner = c.record_path().read_bytes()
        first_hold.write_text("")
        out, _ = c.finish(first, None)
        status, kept = json.loads(out)["status"], c.record_path().read_bytes()
        credit((c.code, status) == (1, "Changed") and kept == winner,
               {"reverse_order_sign_ins/late-window/overwrote": lambda: (c.code, status) == (0, "Ok")
                and kept != winner}, label + ": the winner stays")
        equal(c.summary(), ("active", 1, joined(GMAIL_SCOPE)) if between else ("active", 2, both), label + ": record")


def refresh_during_sign_in(c):
    c.put([GMAIL_SCOPE])
    process, hold = held_sign_in(c, "docs", "hold")
    c.token = lambda request: reply(body=json.dumps({"access_token": "canary-access-2", "expires_in": 3600}).encode())
    c.cli("refresh")
    equal(c.summary(), ("active", 2, GMAIL_SCOPE), "refreshed")
    hold.write_text("")
    out, _ = c.finish(process)
    equal(json.loads(out)["status"], "Ok", "saved")
    equal(c.summary(), ("active", 3, joined(GMAIL_SCOPE, DOCS_SCOPE)), "record")


def one_refresh(c):
    c.put([GMAIL_SCOPE], expires_at=int(time.time()) - 10)
    c.token = lambda request: reply(body=json.dumps(
        {"access_token": "canary-access-2", "expires_in": 3600}).encode(), delay=1)
    processes = [c.start("lease", need="gmail") for _ in range(6)]
    results = [json.loads(c.finish(p)[0]) for p in processes]
    equal({r["status"] for r in results}, {"Ok"}, "all")
    wanted = hashlib.sha256(b"canary-access-2").hexdigest()
    same({r["access_sha"] for r in results}, {wanted}, "one token")
    equal(len(c.google.requests), 1, "one POST")
    same(form_pairs(c.google.requests[0]["body"], "form"), REFRESH_FORM, "form")


def refresh_outcomes(c):
    c.put([GMAIL_SCOPE])
    before = c.record_path().read_bytes()
    bad = c.serve(GOOGLE, c.answer_google, leaf="wrong_san")
    rows = [("503", reply(503), 5, "TEMPORARY", "Google could not answer", None),
            ("invalid_client", reply(401, b'{"error":"invalid_client"}'), 3, "CONFIG", "refused the OAuth client", None),
            ("closed", reply(close=True), 5, "TEMPORARY", "Google was not reached", None),
            ("certificate", reply(), 5, "TEMPORARY", "Google was not reached", bad)]
    for label, answer, code, name, text, server in rows:
        c.token = lambda request, answer=answer: answer
        out, err = c.cli("refresh", code=None, server=server)
        if label == "closed":
            credit(c.code == code, {"refresh_outcomes/closed/rejected": lambda: c.code == 4
                   and c.summary()[0] == "rejected"}, label + ": not a refusal")
        exit_is(c.code, code)
        error = error_of(err)
        require(error["code"] == name, label + ": code")
        require(text in error["message"], label + ": message")
        same(c.record_path().read_bytes(), before, label + ": record")
    same(bad.requests, [], "no plaintext to a wrong certificate")
    c.token = lambda request: reply(400, b'{"error":"invalid_grant","error_description":"expired"}')
    sent = len(c.google.requests)
    for label in ("invalid_grant", "again"):
        _, err = c.cli("refresh", code=4)
        same(error_of(err)["message"], 'Google no longer accepts the sign-in of "google-personal". '
             "Run: noko google auth login --account google-personal", label + ": message")
    equal(len(c.google.requests), sent + 1, "the second call sends nothing")
    equal(c.summary()[0], "rejected", "state")


def service_writer_profile(c):
    cloud = "https://www.googleapis.com/auth/cloud-platform"
    args = ("--account", "cloud", "--service", "google-service:writer", "--no-browser")
    url, out, _ = c.sign_in(*args, account="cloud")
    equal(url.params["scope"], cloud, "exact writer consent")
    equal(json.loads(out)["services"], ["google-service:writer"], "bound role")

    sent = len(c.google.requests)
    out, _ = c.finish(c.start("service-lease", need="google-service:admin", account="cloud"))
    equal(json.loads(out)["status"], "Scope_Missing", "writer cannot lease for billing")
    same(len(c.google.requests), sent, "role refusal sends nothing")
    out, _ = c.finish(c.start("service-lease", need="google-service:writer", account="cloud"))
    equal(json.loads(out)["status"], "Ok", "writer can lease")
    same(len(c.google.requests), sent, "cached token")

    index = c.record_path("cloud").with_suffix(".role-v1")
    original_index = index.read_bytes()
    index.unlink()
    out, _ = c.finish(c.start("service-lease", need="google-service:writer", account="cloud"))
    equal(json.loads(out)["status"], "Scope_Missing", "unpublished index denies lease")
    same(len(c.google.requests), sent, "missing index sends nothing")
    install(index, original_index)
    initial = c.record_path("cloud").read_bytes()
    def refresh(request):
        same(form_pairs(request["body"], "form"),
             [("grant_type", "refresh_token"), ("refresh_token", EXCHANGED[1]),
              ("client_id", CLIENT_ID), ("client_secret", CLIENT_SECRET)],
             "exact role refresh form")
        return reply(body=json.dumps(
            {"access_token": "canary-access-2", "expires_in": 3600, "scope": ""}).encode())
    c.token = refresh
    c.cli("refresh", "--account", "cloud", code=None, account="cloud")
    require(c.code != 0, "an empty explicit scope refuses refresh")
    same(c.record_path("cloud").read_bytes(), initial, "refusal preserves tokens")
    c.token = lambda _: reply(body=b'{"access_token":"canary-access-2","expires_in":3600}')
    out, _ = c.cli("refresh", "--account", "cloud", account="cloud")
    equal(json.loads(out)["services"], ["google-service:writer"], "refresh preserves binding")
    equal(c.summary("cloud"), ("active", 2, cloud), "refresh rotates tokens once")
    current_index = index.read_bytes()
    install(index, original_index)
    out, _ = c.finish(c.start("service-lease", need="google-service:writer", account="cloud"))
    equal(json.loads(out)["status"], "Scope_Missing", "stale inode denies lease")
    install(index, current_index)
    out, _ = c.finish(c.start("service-lease", need="google-service:writer", account="cloud"))
    equal(json.loads(out)["status"], "Ok", "current index permits the current login")


def refused_seeds(c):
    """A supplied field that cannot become a secret stores nothing, and each
    state is staged as asked."""
    for account, state, generation in (("seeded", "active", 1), ("refused", "rejected", 2), ("ended", "revoked", 2)):
        c.put([GMAIL_SCOPE], account=account, state=state)
        equal(c.summary(account)[:2], (state, generation), "staged " + state)
    before = c.record_path("seeded").read_bytes()
    for field in SECRETS:
        for account in ("seeded", "never"):
            supplied = {**SECRETS, field: "canary-" + "x" * SECRET_LIMIT}
            out, err = c.finish(c.start("put", supplied, account=account, scopes=GMAIL_SCOPE, state="active",
                                        expires_at=1), 2)
            require(out == "" and err.startswith("driver:"), field + ": refused seed")
    same(c.record_path("seeded").read_bytes(), before, "refused seeds: record")
    require(not c.record_path("never").exists(), "refused seeds: a record was made")


def missing_scope(c):
    refused_seeds(c)
    c.put([GMAIL_SCOPE], account="work", expires_at=1)
    result = c.lease("calendar", account="work")
    same((result["status"], result["message"]), (
        "Scope_Missing", 'The Google account "work" has not allowed calendar:reader. '
        "Run: noko google auth login --account work --service calendar:reader"), "lease")
    equal(c.lease("gmail", account="nobody")["status"], "Not_Signed_In", "absent")
    same(c.google.requests, [], "nothing sent")


def several_accounts(c):
    c.put([GMAIL_SCOPE], account="beta", state="rejected")
    c.put([DOCS_SCOPE], account="alpha", expires_at=4_000_000_000)
    # 0 is a sign-in that never expires: the driver must store it as given.
    c.put([DOCS_SCOPE], account="delta", expires_at=0)
    equal(c.record("delta")["expires-at"], "0", "the stored zero")
    damaged = c.record_path("gamma")
    damaged.write_text("nonsense\n")
    damaged.chmod(0o600)
    out, _ = c.cli("accounts")
    rows = json.loads(out)["accounts"]
    equal([(r["account"], r["state"], r["services"]) for r in rows], [
        ("alpha", "ready", ["docs:reader"]), ("beta", "sign_in_again", ["gmail:reader"]), ("delta", "ready", ["docs:reader"]),
        ("gamma", "unreadable", [])], "accounts")
    equal([r["expiresAt"] for r in rows], [4_000_000_000, 0, 0, 0], "expiry")
    same(c.google.requests, [], "nothing sent")


def revoke_confirmed(c):
    for account, answer, text in (
            ("work", reply(body=b"{}"), 'Google confirmed: the access of "work" ended.'),
            ("old", reply(400, b'{"error":"invalid_token"}'), "Google no longer knew this sign-in.")):
        c.put([GMAIL_SCOPE], account=account)
        before = c.record_path(account).read_bytes()
        at_request = []

        def revoke(request, account=account, answer=answer, at_request=at_request):
            at_request.append(c.record_path(account).read_bytes())
            return answer
        c.revoke = revoke
        said = c.dir / f"said-{account}"
        out, err = c.cli("revoke", "--account", account, "--confirm-account", account, account=account,
                         say_file=str(said))
        same(at_request, [before], "unchanged while Google is asked")
        require(text in err, account + ": confirmation")
        equal(said.read_text(), "Ok Active 1\n", "stated before the change")
        same(json.loads(out), {"status": "ok", "account": account}, "result")
        equal(c.summary(account)[:2], ("revoked", 2), "revoked")
        require(b"canary" not in c.record_path(account).read_bytes(), "a secret stayed in the record")
        revoked_token(c)
        equal(c.google.requests[-1]["path"], "/revoke", "endpoint")
    # A sign-in Google already refuses is only rewritten here, and said so before.
    c.put([GMAIL_SCOPE], account="refused", state="rejected")
    sent = len(c.google.requests)
    said = c.dir / "said-refused"
    out, err = c.cli("revoke", "--account", "refused", "--confirm-account", "refused", account="refused",
                     say_file=str(said))
    require('Google already refuses the sign-in of "refused"' in err, "refused: notice")
    equal(said.read_text(), "Ok Rejected 2\n", "refused: stated before the change")
    same(json.loads(out), {"status": "ok", "account": "refused"}, "refused: result")
    equal(c.summary("refused")[:2], ("revoked", 3), "refused: revoked")
    require(b"canary" not in c.record_path("refused").read_bytes(), "refused: a secret stayed in the record")
    equal(len(c.google.requests), sent, "refused: no request")


def revoke_unreachable(c):
    c.put([GMAIL_SCOPE], account="work")
    before = c.record_path("work").read_bytes()
    for label, answer in (("503", reply(503)), ("closed", reply(close=True))):
        c.revoke = lambda request, answer=answer: answer
        _, err = c.cli("revoke", "--account", "work", "--confirm-account", "work", code=5, account="work")
        require("Google did not confirm." in err and "is kept" in error_of(err)["message"], label)
        kept = c.record_path("work").read_bytes()
        if label == "503":
            credit(kept == before, {"revoke_unreachable/503/revoked": lambda: c.summary("work")[0] == "revoked"},
                   label + ": record")
        same(kept, before, label + ": record")
    sent = len(c.google.requests)
    out, err = c.cli("logout", "--account", "work", account="work")
    same(json.loads(out), {"status": "ok", "account": "work"}, "logout")
    require("Google still lists noko" in err, "logout: notice")
    same((c.record("work"), len(c.google.requests)), (None, sent), "removed without a request")


def complete_sign_in(c, account, generation):
    """The text of another active, usable record of the account, made in a store
    of its own so that no lock of the case's store is needed."""
    other = c.dir / f"other-{account}"
    secrets = {"access": f"canary-access-{account}-b", "refresh": f"canary-refresh-{account}-b",
               "client_private": CLIENT_SECRET}
    c.finish(c.start("put", secrets, account=account, root=str(other), scopes=GMAIL_SCOPE, state="active",
                     expires_at=int(time.time()) + 3600))
    path = other / "google" / f"{account}.cred"
    text = re.sub(r"(?m)^generation \d+$", f"generation {generation}", path.read_text())
    path.write_text(text)
    # The production decoder accepts it and lends its token.
    result = c.lease("gmail", account=account, root=str(other))
    wanted = hashlib.sha256(secrets["access"].encode()).hexdigest()
    same((result["status"], result["generation"], result["access_sha"]), ("Ok", generation, wanted),
         account + ": usable replacement")
    return text


def install(path, text):
    """Puts text in place of the record in one step, private from the start."""
    temporary = path.with_name(".replacement.tmp")
    with open(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb" if isinstance(text, bytes) else "w") as file:
        file.write(text)
    os.replace(temporary, path)


def while_replaced(c, account, replacement, args, **values):
    """Runs a command, puts replacement in place while it waits for the lock,
    and returns what it printed to standard error. It is refused and prints no
    result."""
    path = c.record_path(account)
    lock = path.with_suffix(".lock")
    with open(lock, "rb+") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        process = c.start("cli", args=["auth", *args], account=account, **values)
        wait_for_open(c, process, lock)
        install(path, replacement)
    out, err = c.finish(process, 4)
    require(out == "", "a result beside a refusal")
    return err


def revoke_while_replaced(c, account, replacement, **values):
    return while_replaced(c, account, replacement, ["revoke", "--account", account, "--confirm-account", account],
                          **values)


def revoke_leaves(c, account, replacement, label):
    """Revokes while replacement takes the account's place. Nothing is said or
    written. Returns the message of the refusal."""
    said = c.dir / f"said-{account}"
    err = revoke_while_replaced(c, account, replacement, say_file=str(said))
    require(not said.exists(), label + ": a notice about the other sign-in")
    left_alone(c, account, replacement, label + ": record")
    return error_of(err)["message"]


def revoked_token(c):
    same(form_pairs(c.google.requests[-1]["body"], "token"), REVOKE_FORM, "token")


def advised(message, service=""):
    """The advice for a record without a login: check, remove locally, sign in."""
    for words in ('"old" has no login identity', "noko google auth accounts",
                  "noko google auth logout --account old.", "noko google auth login --account old" + service + ".",
                  "Logout does not end the access", "https://myaccount.google.com/permissions"):
        require(words in message, "advice: " + words)
    require("Run the command again" not in message, "a retry cannot help")


def guarded(c, label, record):
    """A sign-in and a revoke of an unchanged unidentified record are refused
    with advice; the record stays and Google is not asked to revoke."""
    install(c.record_path("old"), record)
    sent = len(c.google.requests)
    process, url = c.begin("--account", "old", "--service", "gmail", account="old")
    c.grants(url)
    url.answer()
    _, err = c.finish(process, 1)
    same(error_of(err)["code"], "STORE", label + ": login class")
    advised(error_of(err)["message"], " --service gmail:reader")
    left_alone(c, "old", record, label + ": login record")
    said = c.dir / f"said-guarded-{label}"
    out, err = c.cli("revoke", "--account", "old", "--confirm-account", "old", code=4, account="old",
                     say_file=str(said))
    advised(error_of(err)["message"])
    require(not said.exists() and out == "", label + ": a notice or a success")
    left_alone(c, "old", record, label + ": revoke record")
    equal([r["path"] for r in c.google.requests[sent:]], ["/token"], label + ": only the exchange")


def replaced_before_revoke(c):
    for account, state, generation in (("refused", "rejected", 2), ("live", "active", 1)):
        c.put([GMAIL_SCOPE], account=account, state=state)
        equal(c.summary(account)[:2], (state, generation), account + ": prepared")
        # Another login takes the account, at the same generation, after revoke has
        # read it and before revoke holds the lock.
        replacement = complete_sign_in(c, account, generation)
        require(c.record(account)["login"] not in replacement, account + ": another login")
        message = revoke_leaves(c, account, replacement, account)
        same(message, f'Another sign-in of "{account}" replaced the one this command started with, '
             "so it was left alone. Run the command again.", account + ": message")
        same(c.google.requests, [], account + ": no request")


def refresh_refused(c, start, replacement, label):
    """A forced refresh reads start, and replacement takes the account before the
    lock. Whatever Google would answer, it is not asked, and the replacement is
    neither rewritten nor reported as refreshed."""
    answers = {"success": lambda request: reply(body=json.dumps({"access_token": "canary-access-2",
                                                                "expires_in": 3600}).encode()),
               "invalid_grant": lambda request: reply(400, body=json.dumps({"error": "invalid_grant"}).encode())}
    for name, answer in answers.items():
        install(c.record_path("work"), start)
        c.token = answer
        sent = len(c.google.requests)
        err = while_replaced(c, "work", replacement, ["refresh", "--account", "work"])
        same(error_of(err)["code"], "AUTH_REQUIRED", f"{label}/{name}: class")
        same(error_of(err)["message"], 'Another sign-in of "work" replaced the one this command started with, '
             "so it was left alone. Run the command again.", f"{label}/{name}: message")
        equal(len(c.google.requests), sent, f"{label}/{name}: no request")
        left_alone(c, "work", replacement, f"{label}/{name}: record")


def replaced_before_refresh(c):
    """A forced refresh is for the record it read first. Another one that takes
    the account before the lock, at the same generation, is neither sent to
    Google nor rewritten, also when neither has a login."""
    c.put([GMAIL_SCOPE], account="work")
    equal(c.summary("work")[:2], ("active", 1), "prepared")
    original = c.record_path("work").read_text()
    replacement = complete_sign_in(c, "work", 1)
    require(c.record("work")["login"] not in replacement, "another login")
    refresh_refused(c, original, replacement, "identified")

    legacy = {tokens: first_format(original, tokens) for tokens in ("a", "b")}
    require(legacy["a"] != legacy["b"], "two records")
    refresh_refused(c, legacy["a"], legacy["b"], "legacy by legacy")
    refresh_refused(c, legacy["a"], replacement, "legacy by identified")

    # Unchanged, the first format is refreshed once into the second, still
    # without a login, and that form is bound to its file in the same way.
    install(c.record_path("work"), legacy["a"])
    c.token = lambda request: reply(body=json.dumps({"access_token": "canary-access-2", "expires_in": 3600}).encode())
    sent = len(c.google.requests)
    c.cli("refresh", "--account", "work", account="work")
    equal(len(c.google.requests), sent + 1, "one refresh")
    refreshed = c.record_path("work").read_text()
    require(refreshed.startswith("noko-credential 2\n") and "\nlogin " + "0" * 32 + "\n" in refreshed,
            "refreshed: the second format without a login")
    equal(c.summary("work")[:2], ("active", 2), "refreshed")
    refresh_refused(c, refreshed, complete_sign_in(c, "work", 2), "rewritten legacy by identified")


def first_format(text, tokens):
    """The record as the first format wrote it: no login, and other tokens."""
    old = re.sub(r"(?m)^login [0-9a-f]{32}\n", "", text).replace("noko-credential 2\n", "noko-credential 1\n", 1)
    return old.replace("canary-access-0", f"canary-access-{tokens}").replace("canary-refresh-0", f"canary-refresh-{tokens}")


def unidentified_records(c):
    """Two records without a login, equal in account, state, generation and
    scopes, are not known to be one sign-in."""
    records = {}
    c.put([GMAIL_SCOPE], account="old")
    text = c.record_path("old").read_text()
    for tokens in ("a", "b"):
        records[tokens] = first_format(text, tokens)
        install(c.record_path("old"), records[tokens])
        result = c.lease("gmail", account="old")
        wanted = hashlib.sha256(f"canary-access-{tokens}".encode()).hexdigest()
        same((result["status"], result["access_sha"]), ("Ok", wanted), tokens + ": decodes")
    require(records["a"] != records["b"], "two records")

    install(c.record_path("old"), records["a"])
    hold = c.dir / "hold"
    process, url = c.begin("--account", "old", "--service", "gmail", operation="hold", hold=str(hold), account="old")
    c.grants(url)
    url.answer()
    c.exchanged(hold)
    sent = len(c.google.requests)
    install(c.record_path("old"), records["b"])
    hold.write_text("")
    out, _ = c.finish(process, None)
    status, kept = json.loads(out)["status"], c.record_path("old").read_bytes()
    replacement = records["b"].encode()
    credit((c.code, status) == (1, "Changed") and kept == replacement,
           {"unidentified_records/consent/overwrote": lambda: (c.code, status) == (0, "Ok")
            and kept != replacement and c.summary("old")[:2] == ("active", 2)}, "consent: record")

    install(c.record_path("old"), records["a"])
    advised(revoke_leaves(c, "old", records["b"], "revoke"))
    equal(len(c.google.requests), sent, "nothing sent after the exchange")

    guarded(c, "unchanged", records["a"])
    # A refresh rewrites the first format as the second one, still without a login.
    install(c.record_path("old"), records["a"])
    c.token = lambda request: reply(body=json.dumps({"access_token": "canary-access-2", "expires_in": 3600}).encode())
    c.cli("refresh", "--account", "old", account="old")
    refreshed = c.record_path("old").read_text()
    require(refreshed.startswith("noko-credential 2\n") and "\nlogin " + "0" * 32 + "\n" in refreshed,
            "refreshed: the second format without a login")
    guarded(c, "refreshed", refreshed)


def wait_for_open(c, process, path):
    """Waits until the process has the file open, so that it is at the lock."""
    def opened():
        if process.poll() is not None:
            c.ended_early(process, "the driver ended before the lock")
        listed = subprocess.run(["/usr/sbin/lsof", "-t", "--", str(path)], capture_output=True, text=True,
                                timeout=PROCESS_LIMIT).stdout.split()
        return str(process.pid) in listed
    wait_for(opened, "the driver at the lock")


def launcher(c):
    args, taken, pid = c.dir / "args", c.dir / "input", c.dir / "pid"
    fake = c.dir / "fake"
    fake.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$@\" > '{args}'\n/bin/cat > '{taken}'\n")
    fake.chmod(0o700)
    url = "https://accounts.google.com/o/oauth2/v2/auth?client_id=a.b&scope=x%20y&state=s_1-~"
    c.exempt.update({args, taken})

    def launch(program, address, **values):
        process = c.start("launch", program=str(program), url=address, **values)
        return c.finish(process)[0].strip()
    equal(launch(fake, url), "true", "launch")
    equal(args.read_text(), "-\n", "arguments")
    equal(taken.read_text(), f'open location "{url}"\n', "input")
    args.unlink()
    equal(launch(fake, 'https://x/?a="b'), "false", "a quote")
    require(not args.exists(), "the program ran for a refused URL")
    hang = c.dir / "hang"
    hang.write_text(f"#!/bin/sh\necho $$ > '{pid}'\nexec /bin/sleep 600\n")
    hang.chmod(0o700)
    started = time.monotonic()
    equal(launch(hang, url), "false", "hang")
    require(10 <= time.monotonic() - started <= 60, "killed after 10 s")
    try:
        os.kill(int(pid.read_text()), 0)
    except ProcessLookupError:
        return
    raise AssertionError("the program is still running")


def gmail_consumer(c):
    c.put([GMAIL_SCOPE])
    mail = c.serve(GMAIL, [reply(body=b'{"messagesTotal":3,"threadsTotal":2}')])
    out, _ = c.finish(c.start("gmail", gmail=mail))
    equal(json.loads(out), {"ok": True, "data": {"messagesTotal": 3, "threadsTotal": 2}}, "profile")
    require(mail.requests[0]["path"].startswith("/gmail/v1/users/me/profile"), mail.requests[0]["path"])
    same(mail.header_values("authorization"), [[BEARER]], "bearer once")
    same(c.google.requests, [], "no refresh")


# The shipped noko. It never receives a valid code and never refreshes, checks
# or revokes a record with tokens, because that would contact Google.

def url_text(line):
    """The one decoding of the URL line, strict, without its ending. A line that
    is no text fails at a fixed label: the decoder's error would quote it."""
    try:
        return line.decode("utf-8").strip()
    except UnicodeDecodeError:
        raise Mismatch("URL is not text") from None


def url_line(stream, limit):
    """The first line of stream that is a URL. Only the current line is kept, at
    most URL_LIMIT bytes and its ending; earlier lines are dropped undecoded. A
    child that stays silent, also in the middle of a line, fails after limit. The
    labels are fixed, because a line can hold the state of the sign-in. Reads the
    descriptor byte by byte, so that nothing after the line is taken from the
    stream."""
    end = time.monotonic() + limit
    line, overlong = bytearray(), False
    while True:
        left = end - time.monotonic()
        ready = left > 0 and select_ready.select([stream.fileno()], [], [], left)[0]
        require(ready, "no URL in time")
        byte = os.read(stream.fileno(), 1)
        require(byte, "no URL before the output ended")
        if byte == b"\n":
            if not overlong and line.startswith(b"https://"):
                require(len(line.removesuffix(b"\r")) <= URL_LIMIT, "URL too long")
                return url_text(line)
            line.clear()
            overlong = False
        elif len(line) <= URL_LIMIT:
            line += byte
        else:  # one byte more than the URL and the CR of its ending
            require(not line.startswith(b"https://"), "URL too long")
            overlong = True


def shipped_timeout(c, out, err, expected_before_link, expected_message):
    same(out, "", "timeout stdout")
    prefix = "https://accounts.google.com/"
    same((out + err).count(prefix), 1, "one authorization URL")
    lines = err.splitlines()
    same(len(lines), len(expected_before_link) + 2, "timeout stderr line count")
    same(lines[:-2], expected_before_link, "instructions before the link")
    line = lines[-2]
    require(line.startswith(prefix), "authorization URL before the error")
    require(len(line.encode()) <= URL_LIMIT, "URL too long")
    error = error_of(lines[-1])
    require(isinstance(error, dict), "timeout error object")
    same(error.get("code"), "TEMPORARY", "timeout code")
    same(error.get("message"), expected_message, "timeout error message")

    try:
        url = Url(line)
        redirect = urlsplit(url.params["redirect_uri"])
    except (KeyError, ValueError):
        raise Mismatch("malformed authorization URL") from None
    require(redirect.scheme == "http" and url.port and redirect.netloc == f"127.0.0.1:{url.port}",
            "loopback redirect")
    require(refused(url.port), "listener after a timeout")
    require(url.state and line.count(url.state) == 1, "state once on the authorization line")
    require("canary-" not in url.state, "a secret reached output or a file")

    # Exempt only the permitted state occurrence. The rest of the link and
    # every other byte are still scanned for secrets and repeated state.
    before, link, after = c.output.rpartition(line.encode())
    c.output = before + link.replace(url.state.encode(), b"", 1) + after
    c.states.add(url.state)


def noko_cli(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)
    app = home / ".noko/nokoapp"

    def noko(*args, code=0, env=None):
        return shipped_run(c, env or c.environment(home), args, code)

    google_help, err = noko("--help")
    same(err, "", "google help stderr")
    for args in (["auth"], ["auth", "--help"]):
        same(noko(*args), (google_help, ""), "google auth help")
    connector_help, err = shipped_run(c, c.environment(home), ("google-service", "--help"), 0, command="connector")
    same(err, "", "connector help stderr")
    examples = (
        "noko google auth login --account cloud-read --service google-service:reader --no-browser --timeout 300",
        "noko google auth login --account cloud-write --service google-service:writer --no-browser --timeout 300",
    )

    def example_argv(help_text):
        lines = (line.strip() for line in help_text.splitlines())
        return [line.split() for line in lines if line in examples]

    expected_argv = [example.split() for example in examples]
    advertised = example_argv(google_help)
    same(advertised, expected_argv, "ordered Google help example argv")
    same(example_argv(connector_help), expected_argv, "ordered connector help example argv")
    for help_text, fresh_link in ((google_help, "fresh link"), (connector_help, "fresh sign-in link")):
        for phrase in ("running command", "rerun login", fresh_link, "Never paste a callback URL"):
            require(phrase in help_text, "help recovery guidance")
    for phrase in ("explicit --account", "--no-browser with one\n--service google-service:reader",
                   "default is 300 seconds", "--timeout accepts 1-600"):
        require(phrase in google_help, "Google Service help requirements")
    for args in (["auth", "login", "--timeout", "0"], ["auth", "nothing"], ["auth", "revoke", "--account", "a"]):
        same(error_of(noko(*args, code=2)[1])["code"], "USAGE", "usage")
    require(not (home / ".noko").exists(), "help and usage touched HOME")
    equal(json.loads(noko("auth", "accounts")[0]), {"accounts": []}, "no folder")
    require(not (home / ".noko").exists(), "accounts created a folder")

    error = error_of(noko("auth", "login", "--no-browser", code=3)[1])
    require(error["code"] == "CONFIG" and str(app / "google-client.json") in error["message"]
            and "Desktop app" in error["message"], "missing client")
    for words in advertised:
        out, err = noko(*words[2:], code=3)
        same(out, "", "example missing client stdout")
        same(error_of(err), error, "example missing Desktop app client")
    default = app / "google-client.json"
    c.write_client(default, mode=0o644)
    c.exempt.add(default)
    require("chmod 600" in error_of(noko("auth", "login", "--no-browser", code=3)[1])["message"], "mode")
    default.unlink()
    default.symlink_to(c.client)
    require("chmod 600" in error_of(noko("auth", "login", "--no-browser", code=3)[1])["message"], "link")
    default.unlink()

    env = {**c.environment(home), "NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_PATH": str(c.client)}
    out, err = noko("auth", "login", "--no-browser", "--timeout", "1", code=5, env=env)
    timeout_wording(err)
    instruction = "Open this address in a browser to sign in:"
    timeout_message = "No answer arrived from the browser in time."
    shipped_timeout(c, out, err, [instruction], timeout_message)

    reader = advertised[0]
    out, err = noko(*reader[2:-1], "1", code=5, env=env)
    prompt = ("Finish sign-in in this command within 1 second. If it expires, rerun login and use the fresh link. "
              "Never paste a callback URL.")
    shipped_timeout(c, out, err, [prompt, instruction],
                    timeout_message + " The sign-in limit was 1 second. Rerun login with --no-browser and use the "
                    "fresh link. Never paste a callback URL.")
    for account in ("google-personal", "cloud-read", "cloud-write"):
        for suffix in (".cred", ".role-v1"):
            require(not os.path.lexists(app / "credentials/google" / (account + suffix)), "timeout left a record")
    same(c.google.requests, [], "no fixture requests on expiry")

    def start():
        process = subprocess.Popen([str(c.run.noko), "google", "auth", "login", "--no-browser", "--client-file",
                                    str(c.client)], cwd=c.dir, env=c.environment(home), stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        c.processes.append(process)
        return process, Url(url_line(process.stderr, PROCESS_LIMIT))

    process, url = start()
    process.send_signal(signal.SIGINT)
    same(error_of(ended_sign_in(c, process, url, 130))["code"], "CANCELLED", "SIGINT")
    process, url = start()
    equal(visit(url.port, "state=" + "x" * 43 + "&code=junk", url.path)[0], 400, "wrong state")
    equal(visit(url.port, f"state={url.state}&error=access_denied", url.path)[0], 200, "denied")
    same(error_of(ended_sign_in(c, process, url, 4))["code"], "AUTH_REQUIRED", "denied")

    c.store = app / "credentials"
    c.put([GMAIL_SCOPE], account="work")
    out, _ = noko("auth", "accounts")
    equal([(r["account"], r["state"]) for r in json.loads(out)["accounts"]], [("work", "ready")], "accounts")
    out, err = noko("auth", "logout", "--account", "work")
    same(json.loads(out), {"status": "ok", "account": "work"}, "logout")
    same(c.record("work"), None, "record removed")
    same(error_of(noko("auth", "logout", "--account", "work", code=4)[1])["code"], "AUTH_REQUIRED", "again")


CASES = [sign_in, add_service, wrong_state, second_answer, loopback_only, timeout_and_cancel, slow_connections,
         denied, partial_grant, sign_in_again, nothing_granted, crash_before_store, two_sign_ins,
         reverse_order_sign_ins, refresh_during_sign_in, one_refresh, refresh_outcomes, service_writer_profile, missing_scope, several_accounts, revoke_confirmed,
         revoke_unreachable, replaced_before_revoke, replaced_before_refresh,
         unidentified_records, launcher, gmail_consumer, noko_cli]


def run_cases(driver, noko, directory, names=None):
    """Runs the chosen cases; returns {name: Failure} of the failed ones."""
    def setup():
        run = Run(driver, noko, directory)
        return lambda name: Case(run, name)
    return run_suite(CASES, names, setup)


def model(replay, directory):
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    source = ROOT / "odin/connectors/google/signin.qnt"
    rule = "val write = mayReplace(s.seen, record)"
    faults = fault_controls.wanted("verify:google-auth", [("model rule", source, rule)])
    witnesses = ["add_service_run", "cancel_run", "timeout_run", "crash_unsaved_run", "two_sign_ins_run",
                 "reverse_order_run", "recreated_run", "refresh_between_run", "rejected_then_stored_run", "revoke_wins_run", "one_refresh_run",
                 "network_run", "partial_run"]

    def quint(*args, check=True):
        return subprocess.run(["quint", *args], cwd=directory, timeout=PROCESS_LIMIT, check=check,
                              capture_output=not check)

    quint("test", str(source), "--match", "_run$", "--backend", "rust", "--seed=12345",
          "--out-itf", str(directory / "{test}.itf.json"))
    quint("run", str(source), "--invariant=safe", "--max-samples=2000", "--max-steps=30", "--seed=12345",
          "--backend", "rust", "--verbosity=1")
    for seed in range(20):
        quint("run", str(source), "--max-samples=1", "--max-steps=30", f"--seed={seed + 1}", "--backend", "rust",
              "--mbt", "--verbosity=1", "--out-itf", str(directory / f"seed-{seed}.itf.json"))
    traces = sorted(str(p) for p in directory.glob("*.itf.json"))
    equal(len(traces), len(witnesses) + 20, "traces")
    for name in witnesses:
        require((directory / f"{name}.itf.json").stat().st_size > 0, "missing witness " + name)
    # The replay tracks what every trace holds. It proves that only for work that
    # the traces do: an exchange that grants scopes, a refresh and a crash.
    done = [state["lastAction"] for trace in traces for state in json.loads(Path(trace).read_text())["states"]]
    require(any(a["name"] == "exchange" and a["arg"] in ("all", "part") for a in done), "no granting exchange")
    for name in ("refresh", "crash"):
        require(any(a["name"] == name for a in done), "no " + name)
    scratch = directory / "replay-store"
    scratch.mkdir(mode=0o700)
    subprocess.run([str(Path(replay).resolve()), str(scratch), *traces], check=True, timeout=PROCESS_LIMIT)

    # A store that always writes must be caught by the checker.
    if faults:
        text = source.read_text()
        equal(text.count(rule), 1, "the rule to replace")
        mutant = directory / "signin.qnt"
        mutant.write_text(text.replace(rule, "val write = true"))
        broken = quint("run", str(mutant), "--invariant=safe", "--max-samples=20000", "--max-steps=30", "--seed=12345",
                       "--backend", "rust", "--verbosity=1", check=False)
        require(broken.returncode != 0 and b"violation" in (broken.stdout + broken.stderr).lower(),
                "a store that always writes was not found")
        print("model: traces replayed and the blind store violates safe", flush=True)


def main():
    self_test()
    if sys.argv[1:2] == ["model"]:
        if len(sys.argv) != 4:
            sys.exit(__doc__)
        model(*sys.argv[2:])
        return
    driver, noko, directory, names = arguments(sys.argv[1:], __doc__)
    report(run_cases(driver, noko, directory, names), len(select(CASES, names)))


if __name__ == "__main__":
    main()
