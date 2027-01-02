"""Gate for noko calendar (docs/migration/noko-calendar.md, section 9).

usage: check.py model <replay> <dir>
       check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Python plays Google and is the authority for what was sent. Expected values are
written by hand from the design, RFC 3986 and the wire tests of the Rust
version. Every secret starts with "canary-"; none may reach output or a file
other than the credential record. The TLS servers listen on 127.0.0.1 only.
"""
from contextlib import contextmanager
import errno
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
from evidence import (arguments, collect, credit, equal, form_pairs, hand, private_ended, private_exited, report,  # noqa: E402
                      require, run_suite, same, select, self_test, teardown)
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

API, TOKEN_HOST = "www.googleapis.com", "oauth2.googleapis.com"
PROCESS_LIMIT = 1800
P = "https://www.googleapis.com/auth/"
READER = [P + "calendar.events.readonly", P + "calendar.calendarlist.readonly", P + "calendar.freebusy"]
WRITER = [P + "calendar.events", P + "calendar.calendarlist.readonly", P + "calendar.freebusy"]
SECRETS = {"access": "canary-access-0", "refresh": "canary-refresh-0", "client_private": "canary-client-secret"}
BEARER = "Bearer canary-access-0"
# Named here so that no line a traceback shows holds a secret.
CANARY = "canary-"
BEARER1 = "Bearer canary-access-1"
OTHER_ACCESS = "canary-access-b"
REPLACEMENT = {**SECRETS, "access": OTHER_ACCESS, "refresh": "canary-refresh-b"}
ECHOED = '{"v":"x canary-access-0 y"}\n'
PERCENT = "canary-%25Z"
MEMBERS = 262_144  # MAX_RESPONSE_MEMBERS
ECHO_VALUE, ECHO_KEY = {"v": "x canary-access-0 y"}, {"canary-access-0": 1}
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
        teardown(self.processes, self.servers, PROCESS_LIMIT)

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
        payload = json.dumps(secrets).encode() if secrets else None  # fails before there is a child
        process = subprocess.Popen([str(self.run.driver), operation, str(path)], cwd=self.dir, env=self.environment(),
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return hand(self.processes, process, payload)

    def finish(self, process, code=0, echo_checked=True):
        out, err = collect(self.processes, process, PROCESS_LIMIT)
        self.output += out + err
        if echo_checked:
            require(CANARY.encode() not in out + err, "a secret reached the output")
        self.code = process.returncode
        if code is not None:
            private_exited(process.returncode, code, out + err)
        return out.decode(), err.decode()

    def put(self, scopes=WRITER, secrets=SECRETS):
        self.finish(self.start("put", secrets, scopes=" ".join(sorted(scopes)), expires_at=int(time.time()) + 3600))

    def noko(self, api, *args, code=0, **values):
        port = api if isinstance(api, int) else api.port
        return self.finish(self.start("run", port=port, args=list(args), **values), code)

    def observe(self, api, *args, echo_checked=True, **values):
        """A run whose outcome the case judges itself; returns (exit, out, err)."""
        process = self.start("run", port=api.port, args=list(args), **values)
        out, err = self.finish(process, None, echo_checked)
        return private_ended(self.code, (out + err).encode()), out, err

    def pauses(self):
        return [int(x) for x in self.pause_file.read_text().split()] if self.pause_file.exists() else []

    def scan(self):
        everything = self.output
        for path in self.dir.rglob("*"):
            if path.is_file() and path.suffix != ".cred":
                everything += path.read_bytes()
        require(CANARY.encode() not in everything, "a secret reached output or a file")


def error_of(err):
    lines = [x for x in err.splitlines() if x.startswith('{"error"')]
    require(len(lines) == 1, "one error line")
    return json.loads(lines[0])["error"]


def failure(err, code, message, what, *, pauses_matched=None):
    error = error_of(err)
    pair = (error["code"], error["message"])
    if pauses_matched is not None:
        category = next((label for known, label in NOT_REACHED_PAIRS if pair == known), "other")
        pauses = "matched" if pauses_matched else "mismatched"
        what = f"{what} ({category}, pauses {pauses})"
    same(pair, (code, message), what)


def paths(server):
    return [(r["method"], r["path"]) for r in server.requests]


UNKNOWN = "The change may or may not have happened. Look at the calendar before you try again."
UNREAD = "Google accepted the change, but its answer could not be shown. Do not repeat it."
HELP = """noko calendar [--account NAME] calendars
noko calendar [--account NAME] events CALENDAR
noko calendar [--account NAME] event CALENDAR ID
noko calendar [--account NAME] free-busy JSON
noko calendar [--account NAME] graphql [query] QUERY [JSON]
noko calendar [--account NAME] raw-api METHOD PATH ACCESS [JSON]
noko calendar [--account NAME] create CALENDAR JSON
noko calendar [--account NAME] update CALENDAR ID JSON
noko calendar [--account NAME] delete CALENDAR ID

Sign in first: noko google auth login --service calendar
Changes need:  noko google auth login --service calendar:writer
One page is returned. The next is: raw-api GET 'calendars/ID/events?pageToken=...' read
ACCESS is auto, read or write; only write may change a calendar.
"""
LIMITED = "Google limits the number of requests. Try again later. Nothing was changed."


# Cases.

def wire(c):
    c.put()
    api = c.api(answer({"id": "fixture"}), answer({"id": "fixture"}), reply(204))
    outputs = [c.noko(api, "create", "team/one", EVENT)[0], c.noko(api, "update", "team/one", "event/two", EVENT)[0],
               c.noko(api, "delete", "team/one", "event/two")[0]]
    same(outputs, ['{"id":"fixture"}\n', '{"id":"fixture"}\n', "null\n"], "outputs")
    events = BASE + "calendars/team%2Fone/events"
    same(paths(api), [("POST", events), ("PATCH", events + "/event%2Ftwo"), ("DELETE", events + "/event%2Ftwo")],
          "requests")
    same(api.header_values("authorization"), [[BEARER]] * 3, "one Authorization")
    same(api.header_values("content-type"), [["application/json"], ["application/json"], []], "content type")
    same(api.header_values("accept"), [["application/json"]] * 3, "accept")
    made = api.requests[0]["body"].decode()
    request_id = json.loads(made)["conferenceData"]["createRequest"]["requestId"]
    require(UUID4.fullmatch(request_id), "requestId")
    same(made, SENT_EVENT % request_id, "sorted bytes of create")
    same(api.requests[1]["body"].decode(), SENT_EVENT % "discard-me", "update keeps requestId")
    same(api.requests[2]["body"], b"", "delete has no body")
    same(c.tokens.requests, [], "no refresh")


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
        same(out, '{"a":1,"b":2}\n', f"{args} output")
        request = api.requests[-1]
        same((request["method"], request["path"], request["body"]), (method, BASE + path, body), f"{args} request")
    same(len(api.requests), len(rows), "one request each")


def raw(c):
    c.put()
    api = c.api(answer({}), answer({}), reply(204))
    c.noko(api, "raw-api", "GET", "calendars/c/events?pageToken=a%3Db&maxResults=5", "read")
    c.noko(api, "raw-api", "POST", "/calendars/c/events", "write", '{"b":1,"a":2}')
    out, _ = c.noko(api, "raw-api", "DELETE", "calendars/c/events/e", "write")
    same(out, "null\n", "empty answer")
    same(paths(api), [("GET", BASE + "calendars/c/events?pageToken=a%3Db&maxResults=5"),
                       ("POST", BASE + "calendars/c/events"), ("DELETE", BASE + "calendars/c/events/e")], "requests")
    same([r["body"] for r in api.requests], [b"", b'{"a":2,"b":1}', b""], "bodies")


def invalid_sends_nothing(c):
    c.put()
    api = c.api()
    for args in (("event", "", "x"), ("raw-api", "POST", "x", "read"), ("free-busy", "{}"), ("graphql", "{ other }"),
                 ("create", "c", "[1]")):
        out, err = c.noko(api, *args, code=2)
        same(out, "", f"{args} output")
        require(error_of(err)["code"] in ("USAGE", "WRITE_DISABLED"), "refused before sending")
    same((api.connections, c.tokens.connections), (0, 0), "no connection")


def reader_never_writes(c):
    c.put(READER)
    api = c.api()
    for args in (CREATE, ("update", "c", "e", "{}"), ("delete", "c", "e"), ("raw-api", "POST", "x", "write", "{}")):
        code, out, err = c.observe(api, *args)
        if args == CREATE:
            sent = [r["method"] for r in api.requests]
            credit(code == 4 and not sent,
                   {"reader_never_writes/create/sent": lambda: code == 0 and sent == ["POST"]}, "a reader sends nothing")
        private_exited(code, 4, (out + err).encode())
        error = error_of(err)
        require(error["code"] == "AUTH_REQUIRED" and "--service calendar:writer" in error["message"], "the writer role")
    same((api.connections, c.tokens.connections), (0, 0), "no connection")


def rate_limits(c):
    c.put()
    ok = answer({"id": "ok"})
    for label, first, pause in (("429", answer({}, 429), 500),
                                ("403", answer(rate_body("userRateLimitExceeded"), 403), 500),
                                ("Retry-After", answer({}, 429, [("Retry-After", "2")]), 2000)):
        api = c.api(first, ok)
        out, _ = c.noko(api, "create", "primary", EVENT)
        same((out, len(api.requests), c.pauses()), ('{"id":"ok"}\n', 2, [pause]), label)
        same(api.requests[0]["body"], api.requests[1]["body"], label + ": same bytes")
    for value in ("61", "soon"):
        api = c.api(answer({}, 429, [("Retry-After", value)]), ok)
        _, err = c.noko(api, *CREATE, code=5)
        failure(err, "TEMPORARY", LIMITED, value)
        same((len(api.requests), c.pauses()), (1, []), value)
    # A refusal that is cut off may have lost the delay, so nothing is sent again.
    for value in ("61", "soon"):
        api = c.api(reply(429, b'{"error":{}}', [("Retry-After", value)], cut_after=3), ok)
        _, err = c.noko(api, *CREATE, code=5)
        failure(err, "TEMPORARY", LIMITED, "cut " + value)
        same((len(api.requests), c.pauses(), len(c.tokens.requests)), (1, [], 0), "cut " + value)
    api = c.api(answer(rate_body("rateLimitExceeded"), 429))
    _, err = c.noko(api, *CREATE, code=5)
    failure(err, "TEMPORARY", LIMITED, "always limited")
    same((len(api.requests), c.pauses()), (4, [500, 1000, 2000]), "three retries")
    api = c.api(answer(rate_body("rateLimitExceeded", "forbidden"), 403), ok)
    _, err = c.noko(api, *CREATE, code=1)
    failure(err, "SERVICE", "Google answered HTTP 403 (rateLimitExceeded). Nothing was changed.", "mixed reasons")
    same((len(api.requests), c.pauses()), (1, []), "no retry")


def retry_lease_row(c, label, *, lifetime=61, pause_action="", responses=(), exchanges=(),
                    deny=False, exit_code=0, error_code="", reason=""):
    fixed_now = 1_800_000_000
    scopes = " ".join(sorted(WRITER))
    c.finish(c.start("put", SECRETS, scopes=scopes, expires_at=fixed_now + lifetime))
    ok = answer({"id": "ok"})
    limited = answer({}, 429, [("Retry-After", "1")])
    api = c.api(limited, *responses, ok)
    sent_before, connected_before, issued_before = len(c.tokens.requests), c.tokens.connections, c.issued
    observed = []

    def token(request):
        with api.lock:
            observed.append((c.pauses(), len(api.requests)))
        if deny:
            return answer({"error": "invalid_grant"}, 400)
        return c.token(request)

    c.tokens.script = token
    try:
        out, err = c.finish(c.start("run", REPLACEMENT if pause_action == "replace" else None,
                                   port=api.port, args=["create", "primary", EVENT], scopes=scopes,
                                   fixed_now=fixed_now, pause_action=pause_action), exit_code)
    finally:
        c.tokens.script = c.token

    same(c.pauses(), [1000], label + ": one wait")
    sent = c.tokens.requests[sent_before:]
    same(c.tokens.connections - connected_before, len(exchanges), label + ": token connections")
    same([(r["method"], r["path"]) for r in sent], [("POST", "/token")] * len(exchanges),
         label + ": token requests")
    same(observed, [([1000], count) for count in exchanges], label + ": exchange after wait and refusal")
    original_grant = [("grant_type", "refresh_token"), ("refresh_token", SECRETS["refresh"]),
                      ("client_id", "fixture-client"), ("client_secret", SECRETS["client_private"])]
    for request in sent:
        same(form_pairs(request["body"], label + ": token form"), original_grant, label + ": original grant")

    sends = len(responses) + 2 if exit_code == 0 else len(responses) + 1
    same(len(api.requests), sends, label + ": Calendar sends")
    method, path = paths(api)[0]
    same((method, path.split("?", 1)[0]), ("POST", BASE + "calendars/primary/events"), label + ": first request")
    body = api.requests[0]["body"]
    request_id = json.loads(body)["conferenceData"]["createRequest"]["requestId"]
    require(UUID4.fullmatch(request_id), label + ": generated request ID")
    same(body, (SENT_EVENT % request_id).encode(), label + ": create body")
    same([(r["method"], r["path"], r["body"]) for r in api.requests], [(method, path, body)] * sends,
         label + ": identical changes")
    bearers = [[BEARER]]
    for send_index in range(1, sends):
        issued = sum(count <= send_index for count in exchanges)
        bearer = f"Bearer canary-access-{issued_before + issued}" if issued else BEARER
        bearers.append([bearer])
    same(api.header_values("authorization"), bearers, label + ": authorized bearer for each send")
    if exit_code == 0:
        same((out, err), ('{"id":"ok"}\n', ""), label + ": success")
    else:
        same(out, "", label + ": no output")
        error = error_of(err)
        same(error["code"], error_code, label + ": error code")
        require(reason in error["message"], label + ": error reason")


def retry_lease_freshness(c):
    retry_lease_row(c, "inclusive expiry margin", exchanges=(1,))
    retry_lease_row(c, "fresh at wake", lifetime=62)
    for lifetime in (61, 62):
        retry_lease_row(c, f"login replaced with initial lifetime {lifetime}", lifetime=lifetime,
                        pause_action="replace", exit_code=4, error_code="AUTH_REQUIRED", reason="replaced")
    retry_lease_row(c, "refresh denied", exchanges=(1,), deny=True, exit_code=4, error_code="AUTH_REQUIRED",
                    reason="Google no longer accepts the sign-in")
    retry_lease_row(c, "cancelled in wait", pause_action="cancel", exit_code=130, error_code="CANCELLED",
                    reason="Cancelled")
    retry_lease_row(c, "expiry then 401", responses=(reply(401),), exchanges=(1, 2))


def lost_answer(c):
    c.put()
    api = c.api(reply(close=True), answer({}))
    ran = c.observe(api, *CREATE)
    new = [(r["method"], r["path"], r["body"]) for r in api.requests]
    credit(len(new) == 1,
           {"lost_answer/create/repeated": lambda: ran[0] == 0 and len(new) == 2 and new[0] == new[1]}, "one request")
    code, out, err = ran
    private_exited(code, 7, (out + err).encode())
    failure(err, "OUTCOME_UNKNOWN", UNKNOWN, "closed without an answer")
    same(out, "", "no output")
    arrived = c.dir / "arrived"
    api = c.api(reply(silent=True), arrived=arrived)
    _, err = c.noko(api, *CREATE, code=7, cancel_after=str(arrived))
    failure(err, "OUTCOME_UNKNOWN", UNKNOWN, "cancelled while Google waits")
    same(len(api.requests), 1, "one request")
    retry_lease_row(c, "lost after refresh", responses=(reply(close=True),), exchanges=(1,),
                    exit_code=7, error_code="OUTCOME_UNKNOWN", reason=UNKNOWN)


def server_error(c):
    c.put()
    for status in (500, 503):
        api = c.api(answer({}, status), answer({}))
        _, err = c.noko(api, *CREATE, code=7)
        failure(err, "OUTCOME_UNKNOWN", UNKNOWN, str(status))
        same((len(api.requests), c.pauses()), (1, []), str(status))


def answer_unread(c):
    c.put()
    big = b'"' + b"a" * 65534 + b'"'
    for label, action in (("cut", reply(body=b'{"id":"fixture"}', cut_after=5)),
                          ("65537 bytes", reply(body=b'"' + b"a" * 65535 + b'"')),
                          ("not JSON", reply(body=b"not json"))):
        api = c.api(action, answer({}))
        out, err = c.noko(api, *CREATE, code=7)
        failure(err, "CHANGED", UNREAD, label)
        same((out, len(api.requests)), ("", 1), label)
    api = c.api(reply(body=big))
    out, _ = c.noko(api, *CREATE)
    same(out, big.decode() + "\n", "65536 bytes")


CONNECT_FAILURE = "Google was not reached (connection failed). Nothing was changed."
TIMEOUT_FAILURE = "Google was not reached (timeout). Nothing was changed."
CERTIFICATE_FAILURE = "Google was not reached (certificate validation failed). Nothing was changed."
NOT_REACHED_PAIRS = (
    (("TEMPORARY", CONNECT_FAILURE), "connect"),
    (("TEMPORARY", TIMEOUT_FAILURE), "timeout"),
    (("TEMPORARY", CERTIFICATE_FAILURE), "certificate"),
)


@contextmanager
def refused_port():
    # The established client holds its port against ordinary allocation. A
    # fresh connection has a different tuple and finds no listener there.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as client:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            client.bind(("127.0.0.1", 0))
            listener.listen(1)
            client.connect(listener.getsockname())
            peer, _ = listener.accept()
            with peer:
                listener.close()
                yield client.getsockname()[1]


def require_refused(port, what):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.settimeout(2)
        require(probe.connect_ex(("127.0.0.1", port)) == errno.ECONNREFUSED, what)


def not_reached(c):
    c.put()
    with refused_port() as port:
        require_refused(port, "closed port before command")
        _, err = c.noko(port, *CREATE, code=5, expected_api_dials=4)
        require_refused(port, "closed port after command")
        pauses = c.pauses()
        retries = [500, 1000, 2000]
        failure(err, "TEMPORARY", CONNECT_FAILURE, "closed port", pauses_matched=pauses == retries)
        same(pauses, retries, "three retries")
    api = c.api(leaf="wrong_san")
    _, err = c.noko(api, *CREATE, code=5, expected_api_dials=1)
    pauses = c.pauses()
    failure(err, "TEMPORARY", CERTIFICATE_FAILURE, "wrong certificate", pauses_matched=pauses == [])
    same((pauses, api.requests), ([], []), "no retry and no request")


def switched_sign_in(c):
    """Another sign-in with the same role takes the account while the request is
    refused. It is not sent again: the event would land in the other primary
    calendar, and a list would be the other account's."""
    for scopes, args in ((WRITER, CREATE), (READER, ("calendars",))):
        c.put(scopes)
        api = c.serve(API, [reply(401), answer({"id": "ok"})], cls=Replacing)

        def replace(scopes=scopes):
            c.finish(c.start("put", dict(SECRETS, access=OTHER_ACCESS), scopes=" ".join(sorted(scopes)),
                             expires_at=int(time.time()) + 3600))

        api.before = replace
        out, err = c.noko(api, *args, code=4)
        error = error_of(err)
        same((out, error["code"]), ("", "AUTH_REQUIRED"), "sign-in failure")
        require("replaced" in error["message"], "why")
        same(api.header_values("authorization"), [[BEARER]], "one request, of the first sign-in")
        same(c.tokens.requests, [], "no refresh of the other sign-in")


def renewed_once(c):
    c.put()
    api = c.api(reply(401), answer({"id": "ok"}))
    out, _ = c.noko(api, *CREATE)
    same(out, '{"id":"ok"}\n', "after a renewal")
    same([r["path"] for r in c.tokens.requests], ["/token"], "one renewal")
    same(api.header_values("authorization"), [[BEARER], [BEARER1]], "new bearer")
    same(api.requests[0]["body"], api.requests[1]["body"], "same bytes")
    c.put()
    # Ends a command that renews without limit.
    c.token_limit = c.issued + 2
    api = c.api(reply(401))
    code, out, err = c.observe(api, *CREATE)
    credit(len(api.requests) == 2, {"renewed_once/refused-twice/renews-on": lambda: code == 5 and len(api.requests) == 3},
           "two requests")
    private_exited(code, 4, (out + err).encode())
    same(error_of(err)["code"], "AUTH_REQUIRED", "refused twice")
    same(len(api.requests), 2, "two requests")


def read_limits(c):
    c.put(READER)
    big = b'"' + b"a" * (4 * 1024 * 1024 - 2) + b'"'
    out, _ = c.noko(c.api(reply(body=big)), "calendars")
    require(out == big.decode() + "\n", "4 MiB")
    api = c.api(reply(body=b'"a' + big[1:]))
    out, err = c.noko(api, "calendars", code=1)
    failure(err, "RESPONSE", "The answer is larger than noko accepts.", "one byte more")
    same(out, "", "no output")
    most = b"[" + b"0," * (MEMBERS - 1) + b"0]"
    out, _ = c.noko(c.api(reply(body=most)), "calendars")
    require(out == most.decode() + "\n", "the most members")
    over = b"[0," + most[1:]
    out, err = c.noko(c.api(reply(body=over)), "calendars", code=1)
    failure(err, "RESPONSE", "The answer is larger than noko accepts.", "one member more")
    same(out, "", "no output")
    api = c.api(answer({}, 503), answer({}))
    _, err = c.noko(api, "calendars", code=5)
    failure(err, "TEMPORARY", "Google answered HTTP 503.", "503 to a read")
    same(len(api.requests), 1, "no retry")


def token_echo(c):
    c.put()
    code, out, err = c.observe(c.api(answer(ECHO_VALUE)), "calendars", echo_checked=False)
    credit(out == '{"v":"x [REDACTED] y"}\n', {"token_echo/value/shown": lambda:
           (code, out) == (0, ECHOED)}, "the value is redacted")
    require(CANARY not in err, "a secret reached the output")
    private_exited(code, 0, err.encode())
    out, err = c.noko(c.api(answer(ECHO_KEY)), "calendars", code=1)
    failure(err, "RESPONSE", "The answer could not be shown safely.", "key of a read")
    same(out, "", "no output")
    out, err = c.noko(c.api(answer(ECHO_KEY)), *CREATE, code=7)
    failure(err, "CHANGED", UNREAD, "key of a change")
    same(out, "", "no output")

    # A token with a literal '%': it and %25 both stand for it, and both readings
    # are followed.
    c.put(secrets={**SECRETS, "access": PERCENT})
    for form, echo in enumerate((PERCENT, "canary-%25%5A", "canary-%2525Z")):
        api = c.api(answer({"v": f"x {echo} y"}))
        out, _ = c.noko(api, "calendars")
        same(out, '{"v":"x [REDACTED] y"}\n', f"percent form {form}")
        same(api.header_values("Authorization"), [[f"Bearer {PERCENT}"]], "the bearer")
        api = c.api(answer({echo: 1}))
        out, err = c.noko(api, "calendars", code=1)
        failure(err, "RESPONSE", "The answer could not be shown safely.", "percent key of a read")
        same(out, "", "no output")
        api = c.api(answer({echo: 1}), answer({}))
        out, err = c.noko(api, *CREATE, code=7)
        failure(err, "CHANGED", UNREAD, "percent key of a change")
        same((out, len(api.requests)), ("", 1), "sent once")
    escaped = b'{"v":"canary-\\u002525Z"}'
    out, _ = c.noko(c.api(reply(body=escaped)), "calendars")
    same(out, '{"v":"[REDACTED]"}\n', "JSON escape")
    near = '{"v":"canary_%25Y"}'
    out, _ = c.noko(c.api(reply(body=near.encode())), "calendars")
    same(out, near + "\n", "a near miss")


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
    same(len(api.requests), 1, "the redirect is not visited")
    require(secret.encode() not in c.output, "body text reached the output")


# The shipped noko. It never gets a record that would let it send a request.

def noko_cli(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)

    def noko(*args, code=0):
        result = subprocess.run([str(c.run.noko), "calendar", *args], cwd=c.dir, env=c.environment(home),
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        c.output += result.stdout + result.stderr
        same(result.returncode, code, "exit of noko calendar")
        return result.stdout.decode(), result.stderr.decode()

    for args in ((), ("help",), ("--help",), ("-h",), ("--account", "work", "help")):
        same(noko(*args)[0], HELP, "help")

    def lost(command, stdout):
        """Help that cannot be written ends once with a failure of its own."""
        ran = subprocess.run(command, cwd=c.dir, env=c.environment(home), stdin=subprocess.DEVNULL, stdout=stdout,
                             stderr=subprocess.PIPE, timeout=PROCESS_LIMIT)
        same(ran.returncode, 5, "exit of lost help")
        failure(ran.stderr.decode(), "TEMPORARY", "output failed", "lost help")

    for words in ([], ["help"], ["--help"], ["-h"]):
        lost(["/bin/sh", "-c", 'exec "$0" calendar "$@" >&-', str(c.run.noko), *words], None)
    for reading in (True, False):  # a full pipe that would block, then one without a reader
        read, write = os.pipe()
        try:
            if reading:
                os.set_blocking(write, False)
                try:
                    while True:
                        os.write(write, b"x" * 512)
                except BlockingIOError:
                    pass
                try:
                    while True:
                        os.write(write, b"x")
                except BlockingIOError:
                    pass
            else:
                os.close(read)
                read = None
            lost([str(c.run.noko), "calendar", "help"], write)
        finally:
            os.close(write)
            if read is not None:
                os.close(read)
    same(error_of(noko("events", code=2)[1])["code"], "USAGE", "usage")
    same(error_of(noko("events", "", code=2)[1])["code"], "USAGE", "invalid")
    require(not (home / ".noko").exists(), "help or a mistake touched HOME")
    _, err = noko("calendars", code=4)
    require("There is no Google sign-in" in error_of(err)["message"], "no sign-in")
    require(not (home / ".noko").exists(), "a read without a sign-in created a folder")
    (home / ".noko").mkdir(mode=0o700)
    (home / ".noko/nokoapp").mkdir(mode=0o700)
    c.store = home / ".noko/nokoapp/credentials"
    c.put(READER)
    error = error_of(noko(*CREATE, code=4)[1])
    require("--service calendar:writer" in error["message"], "reader record")


CASES = [wire, reads, raw, invalid_sends_nothing, reader_never_writes, rate_limits, retry_lease_freshness,
         lost_answer, server_error,
         answer_unread, not_reached, switched_sign_in, renewed_once, read_limits, token_echo, refusals, noko_cli]


def run_cases(driver, noko, directory, names=None):
    """Runs the chosen cases; returns {name: Failure} of the failed ones."""
    def setup():
        run = Run(driver, noko, directory)
        return lambda name: Case(run, name)
    return run_suite(CASES, names, setup)


def model(replay, directory):
    rule = 'Set("unreached", "limited")'
    faults = fault_controls.wanted("verify:calendar", [("model rule", ROOT / "odin/connectors/calendar/change.qnt", rule)])
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    source = ROOT / "odin/connectors/calendar/change.qnt"
    witnesses = ["applied_run", "retry_run", "renew_run", "lost_run", "longest_run", "unread_run", "cancel_run"]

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
    if faults:
        text = source.read_text()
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
