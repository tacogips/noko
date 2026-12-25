"""Gate for noko calendar (docs/migration/noko-calendar.md, section 9).

usage: check.py model <replay> <dir>
       check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Python plays Google and is the authority for what was sent. Expected values are
written by hand from the design, RFC 3986 and the wire tests of the Rust
version. Every secret starts with "canary-"; none may reach output or a file
other than the credential record. The TLS servers listen on 127.0.0.1 only.
"""
import json
import os
from pathlib import Path
import re
import socket
import ssl
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from evidence import arguments, credit, ended, equal, exited, report, require, run_suite, select, self_test  # noqa: E402
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402

API, TOKEN_HOST = "www.googleapis.com", "oauth2.googleapis.com"
PROCESS_LIMIT = 1800
P = "https://www.googleapis.com/auth/"
READER = [P + "calendar.events.readonly", P + "calendar.calendarlist.readonly", P + "calendar.freebusy"]
WRITER = [P + "calendar.events", P + "calendar.calendarlist.readonly", P + "calendar.freebusy"]
SECRETS = {"access": "canary-access-0", "refresh": "canary-refresh-0", "client_private": "canary-client-secret"}
BEARER = "Bearer canary-access-0"
BASE = "/calendar/v3/"
EVENT = '{"summary":"synthetic","conferenceData":{"createRequest":{"requestId":"discard-me"}}}'
SENT_EVENT = '{"conferenceData":{"createRequest":{"requestId":"%s"}},"summary":"synthetic"}'
UUID4 = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
CREATE = ("create", "primary", '{"summary":"x"}')


def answer(value, status=200, headers=()):
    return reply(status, json.dumps(value).encode(), headers)


def rate_body(*reasons):
    return {"error": {"errors": [{"reason": r} for r in reasons]}}


class Api(Server):
    """A 204 carries no Content-Length, which the client requires."""

    def _answer(self, conn, request):
        with self.lock:
            index = len(self.requests)
        action = self.script[min(index, len(self.script) - 1)]
        if action.get("status") != 204:
            return super()._answer(conn, request)
        with self.lock:
            self.requests.append(request)
        conn.sendall(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        try:
            conn.unwrap()
        except (OSError, ssl.SSLError, ValueError):
            pass


class Replacing(Api):
    """Runs before() once, ahead of the next answer."""

    before = None

    def _answer(self, conn, request):
        before, self.before = self.before, None
        if before:
            before()
        return super()._answer(conn, request)


class Run:
    def __init__(self, driver, noko, directory):
        self.driver, self.noko = Path(driver).resolve(), Path(noko).resolve()
        self.dir = Path(directory).resolve()
        self.dir.mkdir(parents=True, mode=0o700, exist_ok=False)
        self.pki = {}
        for name in (API, TOKEN_HOST):
            home = self.dir / ("pki-" + name)
            home.mkdir(mode=0o700)
            self.pki[name] = Pki.generate(home, domain=name)


class Case:
    def __init__(self, run, name):
        self.run, self.name = run, name
        self.dir = run.dir / name
        self.dir.mkdir(mode=0o700)
        self.store = self.dir / "store"
        self.calls = 0
        self.output = b""
        self.servers, self.processes = [], []
        self.issued = 0
        self.token_limit = None  # /token answers 503 after this many tokens
        self.tokens = self.serve(TOKEN_HOST, self.token)

    def token(self, request):
        if self.token_limit is not None and self.issued >= self.token_limit:
            return reply(503)
        self.issued += 1
        return answer({"access_token": f"canary-access-{self.issued}", "expires_in": 3599, "token_type": "Bearer"})

    def serve(self, host, script, leaf="good", cls=Server, **extra):
        server = cls(*self.run.pki[host].leaves[leaf], script=script, **extra)
        self.servers.append(server)
        return server

    def api(self, *script, leaf="good", **extra):
        return self.serve(API, list(script) or [answer({})], leaf, Api, **extra)

    def close(self):
        for process in self.processes:
            if process.poll() is None:
                process.kill()
                process.wait(PROCESS_LIMIT)
        for server in self.servers:
            server.close()

    def environment(self, home=None):
        return {"HOME": str(home or self.dir), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin"}

    def start(self, operation, secrets=None, port=None, **values):
        self.calls += 1
        grants = [{"host": TOKEN_HOST, "port": self.tokens.port}]
        if port:
            grants.append({"host": API, "port": port})
        self.pause_file = self.dir / f"pauses-{self.calls}"
        config = {"root": str(self.store), "roots": [str(p.ca_pem) for p in self.run.pki.values()], "grants": grants,
                  "account": "google-personal", "pause_file": str(self.pause_file), **values}
        path = self.dir / f"config-{self.calls}.json"
        path.write_text(json.dumps(config))
        process = subprocess.Popen([str(self.run.driver), operation, str(path)], cwd=self.dir, env=self.environment(),
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(process)
        self.secrets = json.dumps(secrets).encode() if secrets else b""
        return process

    def finish(self, process, code=0, echo_checked=True):
        out, err = process.communicate(self.secrets, timeout=PROCESS_LIMIT)
        self.secrets = b""
        self.output += out + err
        if echo_checked:
            require(b"canary-" not in out + err, "a secret reached the output")
        self.code = process.returncode
        if code is not None:
            exited(process.returncode, code, out + err)
        return out.decode(), err.decode()

    def put(self, scopes=WRITER):
        self.finish(self.start("put", SECRETS, scopes=" ".join(sorted(scopes)), expires_at=int(time.time()) + 3600))

    def noko(self, api, *args, code=0, **values):
        port = api if isinstance(api, int) else api.port
        return self.finish(self.start("run", port=port, args=list(args), **values), code)

    def observe(self, api, *args, echo_checked=True, **values):
        """A run whose outcome the case judges itself; returns (exit, out, err)."""
        process = self.start("run", port=api.port, args=list(args), **values)
        out, err = self.finish(process, None, echo_checked)
        return ended(self.code, (out + err).encode()), out, err

    def pauses(self):
        return [int(x) for x in self.pause_file.read_text().split()] if self.pause_file.exists() else []

    def scan(self):
        everything = self.output
        for path in self.dir.rglob("*"):
            if path.is_file() and path.suffix != ".cred":
                everything += path.read_bytes()
        require(b"canary-" not in everything, "a secret reached output or a file")


def error_of(err):
    lines = [x for x in err.splitlines() if x.startswith('{"error"')]
    require(len(lines) == 1, "one error line: " + err)
    return json.loads(lines[0])["error"]


def failure(err, code, message, what):
    error = error_of(err)
    equal((error["code"], error["message"]), (code, message), what)


def paths(server):
    return [(r["method"], r["path"]) for r in server.requests]


UNKNOWN = "The change may or may not have happened. Look at the calendar before you try again."
UNREAD = "Google accepted the change, but its answer could not be shown. Do not repeat it."
LIMITED = "Google limits the number of requests. Try again later. Nothing was changed."


# Cases.

def wire(c):
    c.put()
    api = c.api(answer({"id": "fixture"}), answer({"id": "fixture"}), reply(204))
    outputs = [c.noko(api, "create", "team/one", EVENT)[0], c.noko(api, "update", "team/one", "event/two", EVENT)[0],
               c.noko(api, "delete", "team/one", "event/two")[0]]
    equal(outputs, ['{"id":"fixture"}\n', '{"id":"fixture"}\n', "null\n"], "outputs")
    events = BASE + "calendars/team%2Fone/events"
    equal(paths(api), [("POST", events), ("PATCH", events + "/event%2Ftwo"), ("DELETE", events + "/event%2Ftwo")],
          "requests")
    equal(api.header_values("authorization"), [[BEARER]] * 3, "one Authorization")
    equal(api.header_values("content-type"), [["application/json"], ["application/json"], []], "content type")
    equal(api.header_values("accept"), [["application/json"]] * 3, "accept")
    made = api.requests[0]["body"].decode()
    request_id = json.loads(made)["conferenceData"]["createRequest"]["requestId"]
    require(UUID4.fullmatch(request_id), "requestId " + request_id)
    equal(made, SENT_EVENT % request_id, "sorted bytes of create")
    equal(api.requests[1]["body"].decode(), SENT_EVENT % "discard-me", "update keeps requestId")
    equal(api.requests[2]["body"], b"", "delete has no body")
    equal(c.tokens.requests, [], "no refresh")


def reads(c):
    c.put(READER)
    api = c.api(reply(body=b'{"b":2,"a":1}'))
    free = '{"timeMin":"2026-01-01T00:00:00Z","timeMax":"2026-01-02T00:00:00Z","items":[{"z":1,"id":"test","a":2}]}'
    free_sent = (b'{"items":[{"a":2,"id":"test","z":1}],"timeMax":"2026-01-02T00:00:00Z",'
                 b'"timeMin":"2026-01-01T00:00:00Z"}')
    rows = [(("calendars",), "GET", "users/me/calendarList", b""),
            (("events", "primary"), "GET", "calendars/primary/events", b""),
            (("event", "c", "e"), "GET", "calendars/c/events/e", b""),
            (("free-busy", free), "POST", "freeBusy", free_sent),
            (("graphql", "{ calendars }"), "GET", "users/me/calendarList", b""),
            (("graphql", "query { events }", '{"calendar":"c"}'), "GET", "calendars/c/events", b""),
            (("graphql", "{ freeBusy }", '{"input":%s}' % free), "POST", "freeBusy", free_sent)]
    for args, method, path, body in rows:
        out, _ = c.noko(api, *args)
        equal(out, '{"a":1,"b":2}\n', f"{args} output")
        request = api.requests[-1]
        equal((request["method"], request["path"], request["body"]), (method, BASE + path, body), f"{args} request")
    equal(len(api.requests), len(rows), "one request each")


def raw(c):
    c.put()
    api = c.api(answer({}), answer({}), reply(204))
    c.noko(api, "raw-api", "GET", "calendars/c/events?pageToken=a%3Db&maxResults=5", "read")
    c.noko(api, "raw-api", "POST", "/calendars/c/events", "write", '{"b":1,"a":2}')
    out, _ = c.noko(api, "raw-api", "DELETE", "calendars/c/events/e", "write")
    equal(out, "null\n", "empty answer")
    equal(paths(api), [("GET", BASE + "calendars/c/events?pageToken=a%3Db&maxResults=5"),
                       ("POST", BASE + "calendars/c/events"), ("DELETE", BASE + "calendars/c/events/e")], "requests")
    equal([r["body"] for r in api.requests], [b"", b'{"a":2,"b":1}', b""], "bodies")


def invalid_sends_nothing(c):
    c.put()
    api = c.api()
    for args in (("event", "", "x"), ("raw-api", "POST", "x", "read"), ("free-busy", "{}"), ("graphql", "{ other }"),
                 ("create", "c", "[1]")):
        out, err = c.noko(api, *args, code=2)
        equal(out, "", f"{args} output")
        require(error_of(err)["code"] in ("USAGE", "WRITE_DISABLED"), err)
    equal((api.connections, c.tokens.connections), (0, 0), "no connection")


def reader_never_writes(c):
    c.put(READER)
    api = c.api()
    for args in (CREATE, ("update", "c", "e", "{}"), ("delete", "c", "e"), ("raw-api", "POST", "x", "write", "{}")):
        code, out, err = c.observe(api, *args)
        if args == CREATE:
            sent = [r["method"] for r in api.requests]
            credit(code == 4 and not sent,
                   {"reader_never_writes/create/sent": lambda: code == 0 and sent == ["POST"]}, "a reader sends nothing")
        exited(code, 4, (out + err).encode())
        error = error_of(err)
        require(error["code"] == "AUTH_REQUIRED" and "--service calendar:writer" in error["message"], err)
    equal((api.connections, c.tokens.connections), (0, 0), "no connection")


def rate_limits(c):
    c.put()
    ok = answer({"id": "ok"})
    for label, first, pause in (("429", answer({}, 429), 500),
                                ("403", answer(rate_body("userRateLimitExceeded"), 403), 500),
                                ("Retry-After", answer({}, 429, [("Retry-After", "2")]), 2000)):
        api = c.api(first, ok)
        out, _ = c.noko(api, "create", "primary", EVENT)
        equal((out, len(api.requests), c.pauses()), ('{"id":"ok"}\n', 2, [pause]), label)
        equal(api.requests[0]["body"], api.requests[1]["body"], label + ": same bytes")
    for value in ("61", "soon"):
        api = c.api(answer({}, 429, [("Retry-After", value)]), ok)
        _, err = c.noko(api, *CREATE, code=5)
        failure(err, "TEMPORARY", LIMITED, value)
        equal((len(api.requests), c.pauses()), (1, []), value)
    api = c.api(answer(rate_body("rateLimitExceeded"), 429))
    _, err = c.noko(api, *CREATE, code=5)
    failure(err, "TEMPORARY", LIMITED, "always limited")
    equal((len(api.requests), c.pauses()), (4, [500, 1000, 2000]), "three retries")
    api = c.api(answer(rate_body("rateLimitExceeded", "forbidden"), 403), ok)
    _, err = c.noko(api, *CREATE, code=1)
    failure(err, "SERVICE", "Google answered HTTP 403 (rateLimitExceeded). Nothing was changed.", "mixed reasons")
    equal((len(api.requests), c.pauses()), (1, []), "no retry")


def lost_answer(c):
    c.put()
    api = c.api(reply(close=True), answer({}))
    ran = c.observe(api, *CREATE)
    new = [(r["method"], r["path"], r["body"]) for r in api.requests]
    credit(len(new) == 1,
           {"lost_answer/create/repeated": lambda: ran[0] == 0 and len(new) == 2 and new[0] == new[1]}, "one request")
    code, out, err = ran
    exited(code, 7, (out + err).encode())
    failure(err, "OUTCOME_UNKNOWN", UNKNOWN, "closed without an answer")
    equal(out, "", "no output")
    arrived = c.dir / "arrived"
    api = c.api(reply(silent=True), arrived=arrived)
    _, err = c.noko(api, *CREATE, code=7, cancel_after=str(arrived))
    failure(err, "OUTCOME_UNKNOWN", UNKNOWN, "cancelled while Google waits")
    equal(len(api.requests), 1, "one request")


def server_error(c):
    c.put()
    for status in (500, 503):
        api = c.api(answer({}, status), answer({}))
        _, err = c.noko(api, *CREATE, code=7)
        failure(err, "OUTCOME_UNKNOWN", UNKNOWN, str(status))
        equal((len(api.requests), c.pauses()), (1, []), str(status))


def answer_unread(c):
    c.put()
    big = b'"' + b"a" * 65534 + b'"'
    for label, action in (("cut", reply(body=b'{"id":"fixture"}', cut_after=5)),
                          ("65537 bytes", reply(body=b'"' + b"a" * 65535 + b'"')),
                          ("not JSON", reply(body=b"not json"))):
        api = c.api(action, answer({}))
        out, err = c.noko(api, *CREATE, code=7)
        failure(err, "CHANGED", UNREAD, label)
        equal((out, len(api.requests)), ("", 1), label)
    api = c.api(reply(body=big))
    out, _ = c.noko(api, *CREATE)
    equal(out, big.decode() + "\n", "65536 bytes")


def not_reached(c):
    c.put()
    # Bound but not listening: connections are refused, and no other case can
    # take the port while the command runs.
    with socket.socket() as taken:
        taken.bind(("127.0.0.1", 0))
        port = taken.getsockname()[1]
        _, err = c.noko(port, *CREATE, code=5)
        failure(err, "TEMPORARY", "Google was not reached (connection failed). Nothing was changed.", "closed port")
        equal(c.pauses(), [500, 1000, 2000], "three retries")
    api = c.api(leaf="wrong_san")
    _, err = c.noko(api, *CREATE, code=5)
    failure(err, "TEMPORARY", "Google was not reached (certificate validation failed). Nothing was changed.",
            "wrong certificate")
    equal((c.pauses(), api.requests), ([], []), "no retry and no request")


def switched_sign_in(c):
    """Another sign-in with the same role takes the account while the request is
    refused. It is not sent again: the event would land in the other primary
    calendar, and a list would be the other account's."""
    for scopes, args in ((WRITER, CREATE), (READER, ("calendars",))):
        c.put(scopes)
        api = c.serve(API, [reply(401), answer({"id": "ok"})], cls=Replacing)

        def replace(scopes=scopes):
            c.finish(c.start("put", dict(SECRETS, access="canary-access-b"), scopes=" ".join(sorted(scopes)),
                             expires_at=int(time.time()) + 3600))

        api.before = replace
        out, err = c.noko(api, *args, code=4)
        error = error_of(err)
        equal((out, error["code"]), ("", "AUTH_REQUIRED"), "sign-in failure")
        require("replaced" in error["message"], f"why: {error}")
        equal(api.header_values("authorization"), [[BEARER]], "one request, of the first sign-in")
        equal(c.tokens.requests, [], "no refresh of the other sign-in")


def renewed_once(c):
    c.put()
    api = c.api(reply(401), answer({"id": "ok"}))
    out, _ = c.noko(api, *CREATE)
    equal(out, '{"id":"ok"}\n', "after a renewal")
    equal([r["path"] for r in c.tokens.requests], ["/token"], "one renewal")
    equal(api.header_values("authorization"), [[BEARER], ["Bearer canary-access-1"]], "new bearer")
    equal(api.requests[0]["body"], api.requests[1]["body"], "same bytes")
    c.put()
    # Ends a command that renews without limit.
    c.token_limit = c.issued + 2
    api = c.api(reply(401))
    code, out, err = c.observe(api, *CREATE)
    credit(len(api.requests) == 2, {"renewed_once/refused-twice/renews-on": lambda: code == 5 and len(api.requests) == 3},
           "two requests")
    exited(code, 4, (out + err).encode())
    equal(error_of(err)["code"], "AUTH_REQUIRED", "refused twice")
    equal(len(api.requests), 2, "two requests")


def read_limits(c):
    c.put(READER)
    big = b'"' + b"a" * (4 * 1024 * 1024 - 2) + b'"'
    out, _ = c.noko(c.api(reply(body=big)), "calendars")
    require(out == big.decode() + "\n", "4 MiB")
    api = c.api(reply(body=b'"a' + big[1:]))
    out, err = c.noko(api, "calendars", code=1)
    failure(err, "RESPONSE", "The answer is larger than noko accepts.", "one byte more")
    equal(out, "", "no output")
    api = c.api(answer({}, 503), answer({}))
    _, err = c.noko(api, "calendars", code=5)
    failure(err, "TEMPORARY", "Google answered HTTP 503.", "503 to a read")
    equal(len(api.requests), 1, "no retry")


def token_echo(c):
    c.put()
    code, out, err = c.observe(c.api(answer({"v": "x canary-access-0 y"})), "calendars", echo_checked=False)
    credit(out == '{"v":"x [REDACTED] y"}\n', {"token_echo/value/shown": lambda:
           (code, out) == (0, '{"v":"x canary-access-0 y"}\n')}, "the value is redacted")
    require("canary-" not in err, "a secret reached the output")
    exited(code, 0, err.encode())
    out, err = c.noko(c.api(answer({"canary-access-0": 1})), "calendars", code=1)
    failure(err, "RESPONSE", "The answer could not be shown safely.", "key of a read")
    equal(out, "", "no output")
    out, err = c.noko(c.api(answer({"canary-access-0": 1})), *CREATE, code=7)
    failure(err, "CHANGED", UNREAD, "key of a change")
    equal(out, "", "no output")


def refusals(c):
    c.put()
    secret = "body-secret-text"
    body = {"error": {"errors": [{"reason": "notFound"}], "message": secret}}
    _, err = c.noko(c.api(answer(body, 404)), "events", "c", code=1)
    failure(err, "SERVICE", "Google answered HTTP 404 (notFound).", "read")
    _, err = c.noko(c.api(answer(body, 404)), "delete", "c", "e", code=1)
    failure(err, "SERVICE", "Google answered HTTP 404 (notFound). Nothing was changed.", "change")
    _, err = c.noko(c.api(answer(rate_body("accessNotConfigured"), 403)), "calendars", code=1)
    failure(err, "SERVICE", "Google answered HTTP 403 (accessNotConfigured). Enable the Google Calendar API in "
            "your Google Cloud project.", "API off")
    api = c.api(reply(307, headers=[("Location", f"https://{API}/elsewhere")]), answer({}))
    _, err = c.noko(api, *CREATE, code=1)
    failure(err, "SERVICE", "Google answered HTTP 307. Nothing was changed.", "redirect")
    equal(len(api.requests), 1, "the redirect is not visited")
    require(secret.encode() not in c.output, "body text reached the output")


# The shipped noko. It never gets a record that would let it send a request.

def noko_cli(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)

    def noko(*args, code=0):
        result = subprocess.run([str(c.run.noko), "calendar", *args], cwd=c.dir, env=c.environment(home),
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        c.output += result.stdout + result.stderr
        equal(result.returncode, code, f"noko calendar {args}: {result.stderr.decode(errors='replace')[-800:]}")
        return result.stdout.decode(), result.stderr.decode()

    for args in ((), ("help",), ("--help",)):
        require(noko(*args)[0].startswith("noko calendar "), "help")
    equal(error_of(noko("events", code=2)[1])["code"], "USAGE", "usage")
    equal(error_of(noko("events", "", code=2)[1])["code"], "USAGE", "invalid")
    require(not (home / ".noko").exists(), "help or a mistake touched HOME")
    _, err = noko("calendars", code=4)
    require("There is no Google sign-in" in error_of(err)["message"], err)
    require(not (home / ".noko").exists(), "a read without a sign-in created a folder")
    (home / ".noko").mkdir(mode=0o700)
    (home / ".noko/nokoapp").mkdir(mode=0o700)
    c.store = home / ".noko/nokoapp/credentials"
    c.put(READER)
    error = error_of(noko(*CREATE, code=4)[1])
    require("--service calendar:writer" in error["message"], f"reader record: {error}")


CASES = [wire, reads, raw, invalid_sends_nothing, reader_never_writes, rate_limits, lost_answer, server_error,
         answer_unread, not_reached, switched_sign_in, renewed_once, read_limits, token_echo, refusals, noko_cli]


def run_cases(driver, noko, directory, names=None):
    """Runs the chosen cases; returns {name: Failure} of the failed ones."""
    def setup():
        run = Run(driver, noko, directory)
        return lambda name: Case(run, name)
    return run_suite(CASES, names, setup)


def model(replay, directory):
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    source = ROOT / "odin/connectors/calendar/change.qnt"
    witnesses = ["applied_run", "retry_run", "renew_run", "lost_run", "longest_run", "cancel_run"]

    def quint(*args, check=True):
        return subprocess.run(["quint", *args], cwd=directory, timeout=PROCESS_LIMIT, check=check,
                              capture_output=not check)

    quint("test", str(source), "--match", "_run$", "--backend", "rust", "--seed=12345",
          "--out-itf", str(directory / "{test}.itf.json"))
    quint("run", str(source), "--invariant=safe", "--max-samples=2000", "--max-steps=20", "--seed=12345",
          "--backend", "rust", "--verbosity=1")
    for seed in range(20):
        quint("run", str(source), "--max-samples=1", "--max-steps=20", f"--seed={seed + 1}", "--backend", "rust",
              "--mbt", "--verbosity=1", "--out-itf", str(directory / f"seed-{seed}.itf.json"))
    traces = sorted(str(p) for p in directory.glob("*.itf.json"))
    equal(len(traces), len(witnesses) + 20, "traces")
    for name in witnesses:
        require((directory / f"{name}.itf.json").stat().st_size > 0, "missing witness " + name)
    subprocess.run([str(Path(replay).resolve()), *traces], check=True, timeout=PROCESS_LIMIT)

    # A protocol that repeats after a change that took effect must be caught.
    text = source.read_text()
    rule = 'Set("unreached", "limited")'
    equal(text.count(rule), 1, "the rule to replace")
    mutant = directory / "change.qnt"
    mutant.write_text(text.replace(rule, 'Set("unreached", "limited", "lost_done")'))
    broken = quint("run", str(mutant), "--invariant=safe", "--max-samples=20000", "--max-steps=20", "--seed=12345",
                   "--backend", "rust", "--verbosity=1", check=False)
    require(broken.returncode != 0 and b"violation" in (broken.stdout + broken.stderr).lower(),
            "a protocol that repeats after an applied change was not found")
    print("model: traces replayed and the repeating protocol violates safe", flush=True)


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
