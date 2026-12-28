"""Gate for `noko gmail` with a Google sign-in (docs/migration/noko-gmail-read.md,
section 9).

usage: check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Python plays Google's token endpoint and Gmail and is the authority for what was
sent. Expected targets, bodies and outputs are written by hand from the design
and the Gmail REST reference. Every secret starts with "canary-"; none may reach
output or a file other than the credential record. Both TLS servers listen on
127.0.0.1 only.
"""
import base64
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import threading
import time
from urllib.parse import parse_qsl, quote, urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from evidence import (arguments, collect, credit, ended, equal, exited, form_pairs, hand, report,  # noqa: E402
                      require, run_suite, same, select, self_test, teardown)
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402

GOOGLE, GMAIL = "oauth2.googleapis.com", "gmail.googleapis.com"
PROCESS_LIMIT = 1800
SECRET_LIMIT = 16 * 1024  # odin/connectors/secret, MAX_BYTES
P = "https://www.googleapis.com/auth/"
GMAIL_SCOPE = P + "gmail.readonly"
DOCS_SCOPE = P + "documents.readonly"
BASE = "/gmail/v1/users/me/"
QUERY = "from:ann"
ANN, BOB = "Ann@Example.test", "bob@example.test"


def encoded(text):
    return quote(text, safe="")


def fields(mask):
    return "fields=" + encoded(mask)


PART = "partId,filename,mimeType,body(attachmentId,size)"
# The root part and six nested levels, then only the presence of children.
DETAIL_MASK = ("id,threadId,snippet,payload(" + PART + (",parts(" + PART) * 6
               + ",parts(partId)" + ")" * 7)
# The same without the presence of children, as the depth mutant asks for depth7.
UNMARKED_MASK = "id,threadId,snippet,payload(" + PART + (",parts(" + PART) * 6 + ")" * 7
PROFILE_TARGET = BASE + "profile?" + fields("emailAddress,messagesTotal,threadsTotal,historyId")


def list_target(q, first=2, token=""):
    page = "&pageToken=" + encoded(token) if token else ""
    return (BASE + f"messages?maxResults={first}" + page + "&q=" + encoded(q) + "&"
            + fields("messages(id,threadId),nextPageToken"))


def detail_target(message, mask=DETAIL_MASK):
    return BASE + f"messages/{message}?format=full&" + fields(mask)


def detail_targets(message):
    """The targets that are answered. Only depth7 is also answered for the
    unmarked mask, so that the depth mutant gets a successful, shortened detail."""
    masks = (DETAIL_MASK, UNMARKED_MASK) if message == "depth7" else (DETAIL_MASK,)
    return [detail_target(message, mask) for mask in masks]


def attachment_target(message, key):
    return BASE + f"messages/{message}/attachments/{key}?" + fields("size,data")


def projected(node, mask, level=0):
    """A payload as Gmail returns it for the mask that the request really named."""
    out = {k: node[k] for k in ("partId", "filename", "mimeType", "body") if k in node}
    children = node.get("parts")
    if children:
        if level < mask.count("parts(" + PART):
            out["parts"] = [projected(child, mask, level + 1) for child in children]
        elif "parts(partId)" in mask:
            out["parts"] = [{"partId": child["partId"]} for child in children]
    return out


def data_of(raw):
    return {"size": len(raw), "data": base64.urlsafe_b64encode(raw).decode().rstrip("=")}


def json_reply(value, status=200, **extra):
    return reply(status, json.dumps(value).encode(), **extra)


def file_part(part, key, raw, name="a.txt", mime="text/plain"):
    return {"partId": part, "filename": name, "mimeType": mime, "body": {"attachmentId": key, "size": len(raw)}}


class Mail:
    """A mailbox of two list pages: m1 and m2, then m3."""

    def __init__(self):
        self.pages = {"": (["m1", "m2"], "p2"), "p2": (["m3"], "")}
        self.threads = {"m1": "t1", "m2": "t2", "m3": "t3"}
        self.payloads = {m: {"partId": "", "filename": "", "mimeType": "text/plain", "body": {"size": 1}}
                         for m in self.threads}
        self.raw = {}  # (message, key) -> bytes
        self.address = {}  # bearer -> address, ANN when absent
        # before(kind, id, request) may return a reply that replaces the answer.
        self.before = lambda kind, name, request: None

    def attach(self, message, part, key, raw, **values):
        payload = self.payloads[message]
        payload["mimeType"] = "multipart/mixed"
        payload.setdefault("parts", []).append(file_part(part, key, raw, **values))
        self.raw[(message, key)] = raw

    def classify(self, path):
        """(kind, name, body) of a request of a collection; kind None if unknown."""
        if path == PROFILE_TARGET:
            return "profile", "", None
        parts = urlsplit(path)
        query = dict(parse_qsl(parts.query, keep_blank_values=True))
        segments = parts.path[len(BASE):].split("/")
        if segments == ["messages"]:
            token = query.get("pageToken", "")
            if token in self.pages and path == list_target(query.get("q", ""), token=token):
                ids, after = self.pages[token]
                body = {"messages": [{"id": m, "threadId": self.threads[m]} for m in ids]}
                if after:
                    body["nextPageToken"] = after
                return "list", token, body
        if len(segments) == 2 and segments[0] == "messages":
            name = segments[1]
            if name in self.threads and path in detail_targets(name):
                return "detail", name, {"id": name, "threadId": self.threads[name], "snippet": "snip " + name,
                                        "payload": projected(self.payloads[name], query["fields"])}
        if len(segments) == 4 and segments[2] == "attachments":
            key = (segments[1], segments[3])
            if key in self.raw and path == attachment_target(*key):
                return "attachment", key[1], data_of(self.raw[key])
        return None, "", None

    def answer(self, request):
        kind, name, body = self.classify(request["path"])
        if kind is None:
            return reply(404)
        other = self.before(kind, name, request)
        if other is not None:
            return other
        if kind == "profile":
            address = self.address.get(bearer(request), ANN)
            body = {"emailAddress": address, "messagesTotal": 3, "threadsTotal": 3, "historyId": "7"}
        return json_reply(body)


def bearer(request):
    values = [v for k, v in request["headers"] if k.lower() == "authorization"]
    return values[0] if len(values) == 1 else None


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


def status_line(status):
    return '{"ok":false,"status":"%s"}\n' % status


def gather(verb="collect", q=None):
    """The words of a collection of two pages."""
    return [verb, "--q", QUERY if q is None else q, "--first", "2"]


class Case:
    def __init__(self, run, name):
        self.run, self.name = run, name
        self.dir = run.dir / name
        self.dir.mkdir(mode=0o700)
        self.store = self.dir / "store"
        self.folder = self.dir / "gmail"
        self.clock = self.dir / "clock"
        self.calls = 0
        self.output = b""
        self.processes = []
        self.servers = []
        self.refreshes = 0
        self.sent = 0  # body bytes of every Gmail answer
        self.lock = threading.Lock()
        self.token = self.new_token
        self.mail = Mail()
        self.script = self.mail.answer
        self.google = self.serve(GOOGLE, lambda request: self.token(request))
        self.gmail = self.serve(GMAIL, self.answer_gmail)

    def serve(self, host, script):
        server = Server(*self.run.pki[host].leaves["good"], script=script)
        self.servers.append(server)
        return server

    def answer_gmail(self, request):
        action = self.script(request)
        with self.lock:
            self.sent += len(action["body"])
        return action

    def new_token(self, request):
        with self.lock:
            self.refreshes += 1
            number = self.refreshes
        return json_reply({"access_token": f"canary-access-{number}", "expires_in": 3599, "token_type": "Bearer"})

    def refuse_token(self, request):
        return json_reply({"error": "invalid_grant"}, 400)

    def set_clock(self, value):
        temporary = self.dir / "clock.part"
        temporary.write_text(str(value))
        temporary.replace(self.clock)

    def close(self):
        teardown(self.processes, self.servers, PROCESS_LIMIT)

    def environment(self, home=None):
        return {"HOME": str(home or self.dir), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin"}

    def start(self, operation, secrets=None, stdout=subprocess.PIPE, **values):
        self.calls += 1
        base = {"root": str(self.store), "folder": str(self.folder), "clock_file": str(self.clock),
                "roots": [str(p.ca_pem) for p in self.run.pki.values()],
                "grants": [{"host": GOOGLE, "port": self.google.port}, {"host": GMAIL, "port": self.gmail.port}]}
        base.update(values)
        path = self.dir / f"config-{self.calls}.json"
        path.write_text(json.dumps(base))
        payload = json.dumps(secrets).encode() if secrets else None  # fails before there is a child
        process = subprocess.Popen([str(self.run.driver), operation, str(path)], cwd=self.dir, env=self.environment(),
                                   stdin=subprocess.PIPE, stdout=stdout, stderr=subprocess.PIPE)
        return hand(self.processes, process, payload)

    def finish(self, process, code=0):
        out, err = collect(self.processes, process, PROCESS_LIMIT)
        self.output += out + err
        self.code = ended(process.returncode, out + err, code)
        if code is not None:
            exited(process.returncode, code, out + err)
        return out.decode(), err.decode()

    def lost_stdout(self, operation, *args):
        """A run of the driver whose stdout is a pipe that nobody reads any
        more; returns (exit, stderr)."""
        write = broken_pipe()
        try:
            process = self.start(operation, stdout=write, args=list(args))
        finally:
            os.close(write)
        _, err = collect(self.processes, process, PROCESS_LIMIT)
        self.output += err
        return ended(process.returncode, err), err.decode()

    def put(self, account="google-personal", access="canary-access-0", scopes=GMAIL_SCOPE, state="active",
            expires_at=None):
        secrets = {"access": access, "refresh": "canary-refresh-0", "client_private": "canary-client-secret"}
        self.finish(self.start("put", secrets, account=account, scopes=scopes, state=state,
                               expires_at=int(time.time()) + 3600 if expires_at is None else expires_at))

    def noko(self, *args, code=0):
        return self.finish(self.start("gmail", args=list(args)), code)

    def observe(self, *args):
        """A run whose outcome the case judges itself; returns (exit, out, err)."""
        out, err = self.noko(*args, code=None)
        return self.code, out, err

    def ok(self, *args):
        """A successful run; returns the data of the one output line."""
        return self.answered(self.observe(*args))

    def answered(self, ran):
        code, out, err = ran
        exited(code, 0, (out + err).encode())
        equal(err, "", "stderr of a success")
        require(out.endswith("\n") and out.count("\n") == 1, "one line: " + out)
        value = json.loads(out)
        equal(value["ok"], True, "ok")
        return value["data"]

    def fails(self, status, code, *args):
        """A failed run; returns stderr."""
        return self.refusal(self.observe(*args), status, code)

    def refusal(self, ran, status, code):
        got, out, err = ran
        exited(got, code, (out + err).encode())
        equal(out, status_line(status), f"status line, want {status}")
        return err

    def collect(self, verb="collect", q=QUERY):
        return self.ok(*gather(verb, q))

    def paths(self, since=0):
        return [r["path"] for r in self.gmail.requests[since:]]

    def query(self, sql):
        db = sqlite3.connect(f"file:{quote(str(self.folder / 'gmail.db'))}?mode=ro", uri=True)
        try:
            return db.execute(sql).fetchall()
        finally:
            db.close()

    def rows(self):
        return [r[0] for r in self.query("SELECT id FROM rows ORDER BY id")]

    def scan(self):
        everything = self.output
        for path in self.dir.rglob("*"):
            if path.is_file() and path.suffix != ".cred":
                everything += path.read_bytes()
        require(b"canary-" not in everything, "a secret reached output or a file")


# The collection of two pages: the profile, then list and details of each page.
FIRST_RUN = [PROFILE_TARGET, list_target(QUERY), detail_target("m1"), detail_target("m2"),
             list_target(QUERY, token="p2"), detail_target("m3")]
ITEMS = [{"id": m, "threadId": t, "snippet": "snip " + m} for m, t in (("m1", "t1"), ("m2", "t2"), ("m3", "t3"))]


# Expected values that carry secrets. They are built here, so that no line that
# compares them spells one.
REFRESH_FORM = [("grant_type", "refresh_token"), ("refresh_token", "canary-refresh-0"), ("client_id", "fixture-client"),
                ("client_secret", "canary-client-secret")]


def bearers(*tokens):
    """The Authorization values of the access tokens of these numbers or names."""
    return [f"Bearer canary-access-{token}" for token in tokens]


def seen_bearers(c):
    return [bearer(r) for r in c.gmail.requests]


def login_line(account):
    return f"noko google auth login --account {account}"


# Cases.

def broken_pipe():
    """The write end of a pipe without a reader."""
    read, write = os.pipe()
    os.close(read)
    return write


def refused_seeds(c):
    """A supplied field that cannot become a secret stores nothing, and each
    state is staged as asked."""
    # The active seed never expires: an explicit zero is not the missing value.
    for account, state, generation, expires_at in (("seeded", "active", 1, 0), ("refused", "rejected", 2, None),
                                                   ("ended", "revoked", 2, None)):
        c.put(account=account, state=state, expires_at=expires_at)
        record = (c.store / f"google/{account}.cred").read_text().split("\n")
        require(f"state {state}" in record and f"generation {generation}" in record, "staged " + state)
        if expires_at == 0:
            require("expires-at 0" in record, "staged without an expiry")
    before = (c.store / "google/seeded.cred").read_bytes()
    for field in ("access", "refresh", "client_private"):
        for account in ("seeded", "never"):
            supplied = {"access": "canary-access-0", "refresh": "canary-refresh-0",
                        "client_private": "canary-client-secret", field: "canary-" + "x" * SECRET_LIMIT}
            out, err = c.finish(c.start("put", supplied, account=account, scopes=GMAIL_SCOPE, state="active",
                                        expires_at=1), 2)
            require(out == "" and err.startswith("driver:"), field + ": refused seed")
    same((c.store / "google/seeded.cred").read_bytes(), before, "refused seeds: record")
    require(not (c.store / "google/never.cred").exists(), "refused seeds: a record was made")


def not_signed_in(c):
    def refused(account):
        err = c.fails("denied", 3, "profile", "--account", account)
        require(err.startswith("noko gmail: ") and err.count("\n") == 1, "one line: " + err)
        require(login_line(account) in err, "login command: " + err)
        c.fails("denied", 3, "collect", "--account", account, "--q", QUERY)

    # A query that a read would ignore is refused before anything is looked at.
    for words in (["profile"], ["labels"], ["message", "get", "--id", "m1"], ["thread", "get", "--id", "t1"],
                  ["attachment", "get", "--message", "m1", "--id", "ATT1"]):
        c.fails("invalid", 2, *words, "--q", QUERY)
        c.fails("invalid", 2, *words, "--account", "google-personal", "--q", QUERY)
    equal((len(c.google.requests), len(c.gmail.requests)), (0, 0), "no request")
    require(not c.store.exists() and not c.folder.exists(), "something was made")
    refused("google-personal")  # no credential store at all
    c.put("docs", scopes=DOCS_SCOPE)
    c.put("rejected", state="rejected")
    c.put("revoked", state="revoked")
    for account in ("google-personal", "docs", "rejected", "revoked"):
        refused(account)
    equal((len(c.google.requests), len(c.gmail.requests)), (0, 0), "no request")
    require(not c.folder.exists(), "a folder was made without a sign-in")
    refused_seeds(c)


def reads(c):
    c.put("work", access="canary-access-w")
    label = {"id": "INBOX", "name": "INBOX", "type": "system", "messageListVisibility": "show",
             "labelListVisibility": "labelShow", "color": {"textColor": "#000000", "backgroundColor": "#ffffff"}}
    ref = {"id": "m1", "threadId": "t1"}
    member = {"id": "m1", "threadId": "t1", "snippet": "one"}
    thread = {"id": "t1", "snippet": "all", "historyId": "7"}
    profile = {"emailAddress": "ann@example.test", "messagesTotal": 3, "threadsTotal": 2, "historyId": "99"}
    table = [
        (["profile"], PROFILE_TARGET,
         [(profile, profile), ({"messagesTotal": 0, "threadsTotal": 0}, {"messagesTotal": 0, "threadsTotal": 0})]),
        (["labels"], BASE + "labels?" + fields(
            "labels(id,name,type,messageListVisibility,labelListVisibility,color(textColor,backgroundColor))"),
         [({"labels": [label]}, {"labels": [label]}),
          ({"labels": [{"id": "L1", "name": "Work"}]}, {"labels": [{"id": "L1", "name": "Work"}]}),
          ({}, {"labels": []})]),
        (["message", "get", "--id", "m1"], BASE + "messages/m1?format=metadata&" + fields("id,threadId,snippet"),
         [(member, member), (ref, {**ref, "snippet": ""})]),
        (["messages", "list"], BASE + "messages?maxResults=25&" + fields("messages(id,threadId),nextPageToken"),
         [({"messages": [ref], "nextPageToken": "n1", "resultSizeEstimate": 1},
           {"messages": [ref], "nextPageToken": "n1"}), ({}, {"messages": []})]),
        (["messages", "search", "--q", "a b&c", "--first", "3", "--after", "n/1"],
         list_target("a b&c", first=3, token="n/1"),
         [({"messages": [ref]}, {"messages": [ref]})]),
        (["thread", "get", "--id", "t1"],
         BASE + "threads/t1?format=minimal&" + fields("id,historyId,snippet,messages(id,threadId,snippet)"),
         [({**thread, "messages": [member]}, {**thread, "messages": [member]}),
          ({"id": "t1", "messages": [ref]}, {"id": "t1", "messages": [ref]})]),
        (["threads", "list"], BASE + "threads?maxResults=25&" + fields(
            "threads(id,snippet,historyId),nextPageToken,resultSizeEstimate"),
         [({"threads": [thread], "nextPageToken": "n", "resultSizeEstimate": 1},
           {"threads": [thread], "nextPageToken": "n", "resultSizeEstimate": 1}),
          ({"threads": [{"id": "t1"}]}, {"threads": [{"id": "t1"}]}),
          ({}, {"threads": []})]),
        (["attachment", "get", "--message", "m1", "--id", "ATT1"], attachment_target("m1", "ATT1"),
         [(data_of(b"hello"), {"messageId": "m1", "id": "ATT1", "size": 5})]),
    ]
    for args, target, answers in table:
        for body, want in answers:
            before = len(c.gmail.requests)
            c.script = lambda request, body=body: json_reply(body)
            equal(c.ok(*args, "--account", "work"), want, " ".join(args))
            equal(len(c.gmail.requests), before + 1, "one request")
            request = c.gmail.requests[-1]
            equal((request["method"], request["path"]), ("GET", target), "target")
            same([bearer(request)], bearers("w"), "bearer")
            equal([v for k, v in request["headers"] if k.lower() == "host"], [GMAIL], "host")
    equal(len(c.google.requests), 0, "no refresh")
    require(not c.folder.exists(), "a read made a folder")


def default_account(c):
    c.put()
    c.put("work", access="canary-access-w")
    c.script = lambda request: json_reply({"messagesTotal": 1, "threadsTotal": 1})
    c.ok("profile")
    same(seen_bearers(c), bearers(0), "the default account")


def rejected_token(c):
    c.put()
    answers = iter([json_reply({"error": {"code": 401}}, 401), json_reply({"messagesTotal": 1, "threadsTotal": 1})])
    c.script = lambda request: next(answers)
    ran = c.observe("profile")
    credit(ran[0] == 0, {"rejected_token/profile/renewal": lambda: ran[:2] == (5, status_line("auth"))
                         and c.paths() == [PROFILE_TARGET] and not c.google.requests}, "a renewal after the 401")
    equal(c.answered(ran), {"messagesTotal": 1, "threadsTotal": 1}, "profile")
    same(seen_bearers(c), bearers(0, 1), "bearers")
    equal(c.paths(), [PROFILE_TARGET] * 2, "the same read")
    equal(len(c.google.requests), 1, "one refresh")
    request = c.google.requests[0]
    equal((request["method"], request["path"]), ("POST", "/token"), "token request")
    same(form_pairs(request["body"], "refresh form"), REFRESH_FORM, "refresh form")


def rejected_twice(c):
    c.put()
    c.script = lambda request: reply(401)
    ran = c.observe("profile")
    delta = (len(c.gmail.requests), len(c.google.requests))
    credit(delta == (2, 1), {"rejected_twice/profile/requests": lambda: ran[:2] == (5, status_line("auth"))
                             and delta == (1, 0)}, "one renewal")
    err = c.refusal(ran, "auth", 5)
    require(err.startswith('noko gmail: Gmail refused the sign-in of "google-personal". '), err)
    require(login_line("google-personal") in err, err)


def forbidden_kinds(c):
    c.put()
    rate = "noko gmail: Gmail limits the requests right now. Try again later.\n"
    disabled = ("noko gmail: The Gmail API is not enabled in your Google Cloud project. "
                "Enable it in the console, then try again.\n")
    scope = ('noko gmail: The sign-in of "google-personal" does not allow reading mail. '
             "Run: noko google auth login --account google-personal --service gmail:reader\n")

    def body(word):
        return json.dumps({"error": {"errors": [{"reason": word}]}}).encode()

    table = [(403, body(w), "http", rate) for w in
             ("rateLimitExceeded", "userRateLimitExceeded", "dailyLimitExceeded", "quotaExceeded")]
    table += [(403, body(w), "auth", disabled) for w in ("accessNotConfigured", "SERVICE_DISABLED")]
    table += [(403, body(w), "auth", scope) for w in
              ("insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT")]
    table += [(403, b"", "auth", ""), (429, b"", "http", rate)]
    # Only the reason fields count: prose, other fields and unsound JSON do not.
    table += [(403, b'{"error":{"message":"quotaExceeded","errors":[{"reason":"insufficientPermissions"}]}}',
               "auth", scope),
              (403, b'{"error":{"message":"insufficientPermissions","errors":[{"reason":"rateLimitExceeded"}]}}',
               "http", rate),
              (403, b'{"error":{"errors":[{"reason":"rateLimit\\u0045xceeded"}]}}', "http", rate),
              (403, b'{"error":{"errors":[{"reason":"forbidden","message":"SERVICE_DISABLED"}]}}', "auth", ""),
              (403, b'{"error":{"errors":[{"reason":"rateLimitExceeded"}]}', "auth", "")]
    for status, answer, name, line in table:
        before = len(c.gmail.requests)
        c.script = lambda request, status=status, answer=answer: reply(status, answer)
        what = f"{status} {answer!r}"
        ran = c.observe("profile")
        new = len(c.gmail.requests) - before
        if b"accessNotConfigured" in answer:
            credit(new == 1, {"forbidden_kinds/accessNotConfigured/requests": lambda: ran[0] == 5 and new == 2
                              and len(c.google.requests) == 1}, "one request for a 403")
        equal(c.refusal(ran, name, 5), line, what)
        equal(new, 1, "one request for " + what)
    equal(len(c.google.requests), 0, "no refresh")


def expiry_in_collection(c):
    start = int(time.time())
    c.set_clock(start)
    c.put(expires_at=start + 3600)

    def before(kind, name, request):
        if kind == "detail" and name == "m1":
            c.set_clock(start + 4000)

    c.mail.before = before
    equal(c.collect(), {"pages": 2, "messages": 3, "complete": True}, "collection")
    equal(len(c.google.requests), 1, "one refresh")
    # The mailbox is read again with the new token before the page commits.
    want = FIRST_RUN[:4] + [PROFILE_TARGET] + FIRST_RUN[4:]
    equal(c.paths(), want, "requests")
    same(seen_bearers(c), bearers(0, 0, 0, 1, 1, 1, 1), "bearers")


def renewal_fails(c):
    start = int(time.time())
    c.set_clock(start)
    c.put(expires_at=start + 3600)

    def before(kind, name, request):
        if kind == "list" and name == "p2":
            c.set_clock(start + 4000)

    c.mail.before = before
    c.token = c.refuse_token
    err = c.fails("denied", 3, "collect", "--q", QUERY, "--first", "2")
    require(err.startswith('noko gmail: Google no longer accepts the sign-in of "google-personal". '), err)
    equal(c.paths(), FIRST_RUN[:5], "requests")
    equal(c.rows(), ["m1", "m2"], "page one is stored")

    c.mail.before = lambda kind, name, request: None
    c.put(access="canary-access-9", expires_at=start + 9000)
    equal(c.collect("resume"), {"pages": 1, "messages": 3, "complete": True}, "resume")
    equal(c.paths(5), [PROFILE_TARGET] + FIRST_RUN[4:], "resume requests")


def budget(c):
    c.put()
    refused = []

    def before(kind, name, request):
        if kind == "detail" and name == "m2" and not refused:
            refused.append(True)
            return reply(401, b"x" * 1000)

    c.mail.before = before
    ran = c.observe(*gather())
    credit(ran[0] == 0, {"budget/refused-detail/renewal": lambda: ran[:2] == (5, status_line("auth"))
                         and c.paths() == FIRST_RUN[:4] and not c.google.requests}, "a renewal after the 401")
    equal(c.answered(ran), {"pages": 2, "messages": 3, "complete": True}, "collection")
    equal(len(c.google.requests), 1, "one refresh")
    # The six reads, the refused one and the mailbox read after the renewal.
    equal(len(c.gmail.requests), 8, "requests")
    equal(c.query("SELECT requests,bytes,pend_requests,pend_bytes FROM budgets"), [(8, c.sent, 0, 0)], "budget")


def other_mailbox(c):
    c.put()
    c.collect()
    rows = c.query("SELECT * FROM rows ORDER BY key,id")
    before = len(c.gmail.requests)
    c.mail.address["Bearer canary-access-0"] = BOB
    ran = c.observe(*gather(q="from:bob"))
    credit(ran[0] == 3, {"other_mailbox/next-run/mail-read": lambda: ran[0] == 0
                         and c.paths(before)[:2] == [PROFILE_TARGET, list_target("from:bob")]},
           "no mail of another mailbox")
    err = c.refusal(ran, "denied", 3)
    require(err.startswith('noko gmail: "google-personal" now signs in to another mailbox'), err)
    equal(c.paths(before), [PROFILE_TARGET], "no mail is read")
    equal(c.query("SELECT * FROM rows ORDER BY key,id"), rows, "rows unchanged")
    equal(c.query("SELECT account,address FROM mailboxes"), [("google-personal", "ann@example.test")], "mailbox")


def mailbox_changes_in_page(c):
    start = int(time.time())
    c.set_clock(start)
    c.put(expires_at=start + 3600)
    c.mail.address["Bearer canary-access-1"] = BOB

    def before(kind, name, request):
        if kind == "list" and name == "p2":
            c.set_clock(start + 4000)

    c.mail.before = before
    ran = c.observe(*gather())
    credit(ran[0] == 3, {"mailbox_changes_in_page/second-page/stored": lambda: ran[0] == 0
                         and c.rows() == ["m1", "m2", "m3"]}, "page two of another mailbox")
    err = c.refusal(ran, "denied", 3)
    require("another mailbox" in err, err)
    equal(c.paths(), FIRST_RUN + [PROFILE_TARGET], "requests")
    equal(c.rows(), ["m1", "m2"], "page two is not stored")
    equal(c.query("SELECT gen,done FROM heads"), [(1, 0)], "head")


def long_ids(c):
    c.put()
    key = "A" * 700
    c.mail.pages = {"": (["m1"], "")}
    c.mail.attach("m1", "1", key, b"hello")
    ran = c.observe(*gather())
    # Exit 5 and the three reads also end a lost detail; only the refusal of the answer is the defect.
    credit(ran[0] == 0, {"long_ids/long-attachment-id/refused": lambda: ran[:2] == (5, status_line("bad_response"))
                         and c.paths() == [PROFILE_TARGET, list_target(QUERY), detail_target("m1")]},
           "a long attachment id is collected")
    equal(c.answered(ran), {"pages": 1, "messages": 1, "complete": True}, "collection")
    digest = c.ok("digest", "--q", QUERY, "--first", "2")
    equal([(a["attachmentId"], a["status"], a["preview"]) for a in digest["attachments"]],
          [(key, "extracted", "hello")], "digest")
    before = len(c.gmail.requests)
    equal(c.ok("attachment", "get", "--message", "m1", "--id", key), {"messageId": "m1", "id": key, "size": 5},
          "attachment get")
    equal(c.paths(before), [attachment_target("m1", key)], "target")


def root_file(c):
    c.put()
    c.mail.pages = {"": (["m1"], "")}
    c.mail.payloads["m1"] = {"filename": "note.txt", "mimeType": "text/plain",
                             "body": {"attachmentId": "ATTR", "size": 5}}
    c.mail.raw[("m1", "ATTR")] = b"hello"
    equal(c.collect(), {"pages": 1, "messages": 1, "complete": True}, "collection")
    equal(c.ok("digest", "--q", QUERY, "--first", "2")["attachments"],
          [{"messageId": "m1", "partId": "", "attachmentId": "ATTR", "filename": "note.txt",
            "mimeType": "text/plain", "size": 5, "status": "extracted", "category": "text_attachment",
            "preview": "hello"}], "digest")


def save_file(c):
    c.put()
    raw = bytes(range(256)) * 3
    c.script = lambda request: json_reply(data_of(raw))
    path = c.dir / "out.bin"
    args = ["attachment", "get", "--message", "m1", "--id", "ATT1", "--save", str(path)]
    equal(c.ok(*args), {"messageId": "m1", "id": "ATT1", "size": 768, "path": str(path)}, "save")
    equal(path.read_bytes(), raw, "bytes")
    equal(path.stat().st_mode & 0o7777, 0o600, "mode")
    # JSON has no such escape, so this is not the token and the bytes are saved as they are.
    near = b"binary \\-\\x00 canary\\-access-0 \\"
    c.script = lambda request: json_reply(data_of(near))
    other = c.dir / "near.bin"
    equal(c.ok("attachment", "get", "--message", "m1", "--id", "ATT1", "--save", str(other)),
          {"messageId": "m1", "id": "ATT1", "size": len(near), "path": str(other)}, "save a near miss")
    equal(other.read_bytes(), near, "near miss bytes")
    before = len(c.gmail.requests)
    c.script = lambda request: json_reply(data_of(b"other"))
    ran = c.observe(*args)
    credit(ran[0] == 2 and path.read_bytes() == raw,
           {"save_file/existing-target/replaced": lambda: ran[0] == 0 and path.read_bytes() == b"other"
            and len(c.gmail.requests) == before + 1}, "the file is left")
    err = c.refusal(ran, "invalid", 2)
    equal(err, f"noko gmail: {json.dumps(str(path))} exists already. Nothing was changed.\n", "line")
    equal(len(c.gmail.requests), before, "nothing is downloaded")
    equal(path.read_bytes(), raw, "the file is left")


def padded_data(c):
    """Escaped and literal padding count alike on all three paths that decode
    attachment data; a refusal leaves no file and stores no page."""
    c.put()

    def envelope(data, size):
        return reply(200, ('{"size":%d,"data":"%s"}' % (size, data)).encode())

    get = ["attachment", "get", "--message", "m1", "--id", "ATT1"]
    rows = [(data, 1, True) for data in ("YQ==", "YQ=\\u003d", "YQ\\u003D=")]
    rows += [("YWJj\\u003d", 3, False), ("YQ\\u003dAA", 3, False), ("YQ==\\u003d", 1, False),
             ("YWJjZ\\u003d\\u003d", 3, False)]
    for number, (data, size, good) in enumerate(rows):
        c.script = lambda request, data=data, size=size: envelope(data, size)
        path = c.dir / f"padded-{number}.bin"
        saved = c.observe(*get, "--save", str(path))
        if good:
            equal(c.ok(*get), {"messageId": "m1", "id": "ATT1", "size": size}, f"metadata {data}")
            equal(c.answered(saved), {"messageId": "m1", "id": "ATT1", "size": size, "path": str(path)}, f"save {data}")
            equal(path.read_bytes(), b"a", f"bytes {data}")
        else:
            c.refusal(c.observe(*get), "bad_response", 5)
            c.refusal(saved, "bad_response", 5)
            require(not path.exists(), f"a file for {data}")

        c.script = c.mail.answer
        c.mail.pages = {"": (["m1"], "")}
        c.mail.payloads["m1"] = {"partId": "", "filename": "", "mimeType": "text/plain", "body": {"size": 1}}
        c.mail.attach("m1", "1", "ATT1", b"a" * size)
        c.mail.before = lambda kind, name, request, data=data, size=size: (
            envelope(data, size) if kind == "attachment" else None)
        q = f"from:pad{number}"
        collected = c.observe(*gather(q=q))
        if good:
            equal(c.answered(collected), {"pages": 1, "messages": 1, "complete": True}, f"collect {data}")
            equal(of_query(c, q, "summary", "attachments"), [("a",)], f"preview {data}")
        else:
            c.refusal(collected, "bad_response", 5)
            equal(of_query(c, q, "gen,done", "heads"), [(0, 0)], f"head {data}")
            equal(of_query(c, q, "id", "rows"), [], f"rows {data}")


def cancel(c):
    c.put()
    arrived = threading.Event()

    def before(kind, name, request):
        if kind == "detail" and name == "m3":
            arrived.set()
            return reply(500, delay=60)

    c.mail.before = before
    process = c.start("gmail", args=["collect", "--q", QUERY, "--first", "2"])
    require(arrived.wait(PROCESS_LIMIT), "page two was not reached")
    start = time.monotonic()
    process.send_signal(signal.SIGINT)
    out, err = c.finish(process, 6)
    require(time.monotonic() - start < 10, "cancellation took too long")
    equal(out, '{"ok":false,"status":"cancelled"}\n', "output")
    equal(err, "noko gmail: The pages that finished are kept. Use resume to continue.\n", "line")
    equal(c.rows(), ["m1", "m2"], "page one is stored")
    c.mail.before = lambda kind, name, request: None
    equal(c.collect("resume"), {"pages": 1, "messages": 3, "complete": True}, "resume")


def digest_offline(c):
    c.put()
    c.collect()
    for server in c.servers:
        server.close()
    c.store.rename(c.dir / "gone")
    equal(c.ok("digest", "--q", QUERY, "--first", "2"),
          {"threads": 3, "messages": 3, "complete": True, "items": ITEMS}, "digest")
    # A read whose line is lost is a failure and warns of nothing.
    equal(c.lost_stdout("gmail", "digest", "--q", QUERY, "--first", "2"), (5, ""), "a digest into a closed pipe")
    sent = len(c.gmail.requests)
    database = c.folder / "gmail.db"
    kept = c.folder / "kept.db"
    database.rename(kept)
    err = c.refusal(c.observe("digest", "--q", QUERY, "--first", "2"), "invalid", 2)
    require("was not collected" in err, err)
    require(not database.exists(), "a digest made a database")
    database.mkdir()
    err = c.refusal(c.observe("digest", "--q", QUERY, "--first", "2"), "storage", 5)
    require("collect" not in err.lower(), err)
    database.rmdir()
    kept.rename(database)
    equal(len(c.gmail.requests), sent, "no request")


def noko_cli(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)

    def noko(code, *args):
        done = subprocess.run([str(c.run.noko), "gmail", *args], cwd=c.dir, env=c.environment(home),
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        c.output += done.stdout + done.stderr
        equal(done.returncode, code, " ".join(args) + ": " + done.stderr.decode(errors="replace")[-800:])
        return done.stdout.decode(), done.stderr.decode()

    def unread(code, *args):
        write = broken_pipe()
        try:
            done = subprocess.run([str(c.run.noko), "gmail", *args], cwd=c.dir, env=c.environment(home),
                                  stdin=subprocess.DEVNULL, stdout=write, stderr=subprocess.PIPE,
                                  timeout=PROCESS_LIMIT)
        finally:
            os.close(write)
        c.output += done.stderr
        equal(done.returncode, code, "closed stdout: " + " ".join(args))

    unread(5, "--help")
    unread(2, "digest", "--q", QUERY)  # the earlier failure stays
    out, _ = noko(0, "--help")
    require(out.startswith("usage: noko gmail "), out)
    out, err = noko(3, "profile")
    equal(out, '{"ok":false,"status":"denied"}\n', "a read without a sign-in")
    require(login_line("google-personal") in err, err)
    out, err = noko(2, "digest", "--q", QUERY)
    equal(out, '{"ok":false,"status":"invalid"}\n', "digest before a collection")
    equal(err, "noko gmail: This search was not collected yet. Use collect.\n", "line")
    out, err = c.finish(c.start("gmail", args=["mailbox", "trash-message", "--id", "m1", "--allow-modify",
                                              "--confirm", "m1"]), 3)
    equal(out, status_line("denied"), "the direct reader refuses mailbox mutations")
    equal(err, "", "the reader does not select the mailbox route")
    equal(len(c.gmail.requests), 0, "the direct reader dispatches nothing")
    equal(list(home.iterdir()), [], "nothing is created below HOME")


def only_first(c, refuse):
    """Answers the first request that refuse(kind, request) names with a 401."""
    def before(kind, name, request):
        if refuse(kind, request):
            return reply(401)

    c.mail.before = before


def lease_moves_in_check(c):
    """The list is served under a second token, and the mailbox check of that
    token is refused, so that a third token answers it. The list was never proved
    to belong to the bound mailbox, although the third token is the first one's."""
    c.put()
    only_first(c, lambda kind, request: (kind, bearer(request)) in (
        ("list", "Bearer canary-access-0"), ("profile", "Bearer canary-access-1")))
    ran = c.observe(*gather())
    credit(ran[:2] == (5, status_line("stale")), {
        "lease_moves_in_check/refused-list/renewal": lambda: ran[:2] == (5, status_line("auth"))
        and c.paths() == [PROFILE_TARGET, list_target(QUERY)] and not c.google.requests,
        "lease_moves_in_check/unproved-page/used": lambda: ran[0] == 0 and c.rows() == ["m1", "m2", "m3"],
    }, "the unproved page")
    c.refusal(ran, "stale", 5)
    equal(c.paths(), [PROFILE_TARGET, list_target(QUERY), list_target(QUERY), PROFILE_TARGET, PROFILE_TARGET],
          "requests")
    same(seen_bearers(c), bearers(0, 0, 1, 1, 2), "bearers")
    equal(len(c.google.requests), 2, "two refreshes")
    equal(c.rows(), [], "nothing of the unverified page is stored")
    equal(c.query("SELECT count(*) FROM attachments"), [(0,)], "attachments")
    equal(c.query("SELECT gen,done FROM heads"), [(0, 0)], "head")
    equal(c.query("SELECT requests,bytes,pend_requests,pend_bytes FROM budgets"), [(5, c.sent, 0, 0)], "budget")


def renewal_during_list(c):
    c.put()
    only_first(c, lambda kind, request: kind == "list" and bearer(request) == "Bearer canary-access-0")
    ran = c.observe(*gather())
    credit(ran[0] == 0, {"renewal_during_list/refused-list/renewal": lambda: ran[:2] == (5, status_line("auth"))
                         and c.paths() == FIRST_RUN[:2] and not c.google.requests}, "a renewal after the 401")
    equal(c.answered(ran), {"pages": 2, "messages": 3, "complete": True}, "collection")
    # The mailbox is read with the new token before the list is used.
    equal(c.paths(), FIRST_RUN[:2] + [list_target(QUERY), PROFILE_TARGET] + FIRST_RUN[2:], "requests")
    equal(c.query("SELECT requests,bytes,pend_requests,pend_bytes FROM budgets"), [(8, c.sent, 0, 0)], "budget")


def echoed_token(c):
    c.put()
    plain = json_reply({"id": "m1", "threadId": "t1", "snippet": "Bearer canary-access-0 back"})
    escaped = reply(200, b'{"id":"m1","threadId":"t1","snippet":"canary\\u002daccess\\u002d0"}')
    for answer in (plain, escaped):
        c.script = lambda request, answer=answer: answer
        ran = c.observe("message", "get", "--id", "m1")
        if answer is plain:
            credit(ran[0] == 5, {"echoed_token/plain-snippet/printed": lambda: ran[0] == 0
                                 and json.loads(ran[1])["data"]["snippet"] == "Bearer canary-access-0 back"},
                   "an echo is refused")
        c.refusal(ran, "bad_response", 5)
    near = {"id": "m1", "threadId": "t1", "snippet": "canary_access-0"}
    c.script = lambda request: json_reply(near)
    equal(c.ok("message", "get", "--id", "m1"), near, "a near miss is printed")
    # The token inside the bytes of an attachment shows only after decoding.
    c.script = c.mail.answer
    c.mail.pages = {"": (["m1"], "")}
    c.mail.attach("m1", "1", "ATT1", b"Bearer canary-access-0")
    path = c.dir / "out.bin"
    c.fails("bad_response", 5, "attachment", "get", "--message", "m1", "--id", "ATT1", "--save", str(path))
    require(not path.exists(), "the echo was saved")
    # A JSON escape of one byte of the token is the token too.
    c.mail.raw[("m1", "ATT1")] = b"Bearer canary\\u002daccess-0"
    c.fails("bad_response", 5, "attachment", "get", "--message", "m1", "--id", "ATT1", "--save", str(path))
    require(not path.exists(), "the escaped echo was saved")
    c.mail.raw[("m1", "ATT1")] = b"Bearer canary-access-0"
    c.fails("bad_response", 5, "collect", "--q", QUERY, "--first", "2")
    equal(c.rows(), [], "no page with the echo")
    equal(c.query("SELECT gen,done FROM heads"), [(0, 0)], "head")


def stored_nothing(c, mailboxes):
    """A refused collection left no page: rows, parts, cursors and head."""
    equal(c.query("SELECT account,address FROM mailboxes"), mailboxes, "mailbox")
    equal(c.rows(), [], "no rows")
    equal(c.query("SELECT count(*) FROM attachments"), [(0,)], "attachments")
    equal(c.query("SELECT count(*) FROM cursors"), [(0,)], "cursors")
    equal(c.query("SELECT gen,cursor,done FROM heads"), [(0, "", 0)], "head")


def folded_mailbox_echo(c):
    """An address that spells the token only once it is in lower case."""
    c.put()
    c.mail.address["Bearer canary-access-0"] = "CANARY-ACCESS-0@example.test"
    ran = c.observe(*gather())
    credit(ran[0] == 5, {"folded_mailbox_echo/address/stored": lambda: ran[0] == 0
                         and c.query("SELECT address FROM mailboxes") == [("canary-access-0@example.test",)]},
           "a folded echo is refused")
    err = c.refusal(ran, "bad_response", 5)
    require("canary" not in err.lower(), "the echo reached stderr")
    equal(c.paths(), [PROFILE_TARGET], "no mail is read")
    stored_nothing(c, [])
    equal(c.query("SELECT requests,bytes,pend_requests,pend_bytes FROM budgets"), [(1, c.sent, 0, 0)], "budget")
    # A near miss in the same shape is bound and collected.
    c.mail.address["Bearer canary-access-0"] = "CANARY_ACCESS-0@example.test"
    equal(c.collect("resume"), {"pages": 2, "messages": 3, "complete": True}, "a near miss")
    equal(c.query("SELECT address FROM mailboxes"), [("canary_access-0@example.test",)], "stored in lower case")


def folded_mime_echo(c):
    """A type that spells the token only once it is in lower case, on a part
    that is recorded and never downloaded. The text part before it would be."""
    c.put()
    c.mail.pages = {"": (["m1"], "")}
    c.mail.attach("m1", "1", "ATT1", b"hello")
    c.mail.attach("m1", "2", "ATT2", b"zz", name="b.bin", mime="application/CANARY-ACCESS-0")
    ran = c.observe(*gather())
    credit(ran[0] == 5, {"folded_mime_echo/type/stored": lambda: ran[0] == 0
                         and c.query("SELECT count(*) FROM attachments") == [(2,)]}, "a folded echo is refused")
    err = c.refusal(ran, "bad_response", 5)
    require("canary" not in err.lower(), "the echo reached stderr")
    equal(c.paths(), [PROFILE_TARGET, list_target(QUERY), detail_target("m1")], "nothing is downloaded")
    stored_nothing(c, [("google-personal", "ann@example.test")])
    equal(c.query("SELECT requests,bytes,pend_requests,pend_bytes FROM budgets"), [(3, c.sent, 0, 0)], "budget")
    c.mail.payloads["m1"]["parts"][1]["mimeType"] = "application/CANARY_ACCESS-0"
    equal(c.collect("resume"), {"pages": 1, "messages": 1, "complete": True}, "a near miss")
    attachments = c.ok("digest", "--q", QUERY, "--first", "2")["attachments"]
    equal([(a["attachmentId"], a["mimeType"], a["status"]) for a in attachments],
          [("ATT1", "text/plain", "extracted"), ("ATT2", "application/canary_access-0", "metadata_only")],
          "offline types")


def nested(levels):
    """A payload with one text file whose part is `levels` below the root."""
    node = file_part(".".join(["1"] * levels), "ATTD", b"hello")
    for level in range(levels - 1, 0, -1):
        node = {"partId": ".".join(["1"] * level), "filename": "", "mimeType": "multipart/mixed",
                "body": {"size": 0}, "parts": [node]}
    return {"partId": "", "filename": "", "mimeType": "multipart/mixed", "body": {"size": 0}, "parts": [node]}


def mime_depth(c):
    c.put()
    c.mail.threads["depth7"] = "t7"
    c.mail.payloads["depth7"] = nested(7)
    c.mail.raw[("depth7", "ATTD")] = b"hello"
    c.mail.pages = {"": (["depth7"], "")}
    # What an unmarked request would get: a whole-looking tree without the file.
    kind, _, body = c.mail.classify(detail_target("depth7", UNMARKED_MASK))
    equal(kind, "detail", "the unmarked target")
    require("ATTD" not in json.dumps(body), "the unmarked projection keeps the file")
    ran = c.observe(*gather())
    credit(ran[0] == 5, {"mime_depth/seven-levels/shortened": lambda: ran[0] == 0 and c.rows() == ["depth7"]
                         and c.query("SELECT count(*) FROM attachments") == [(0,)]}, "seven levels are refused")
    err = c.refusal(ran, "limit", 5)
    require("narrower --q" in err, err)
    equal(c.paths(), [PROFILE_TARGET, list_target(QUERY), detail_target("depth7")], "nothing is downloaded")
    equal(c.rows(), [], "no rows")
    equal(c.query("SELECT count(*) FROM attachments"), [(0,)], "attachments")
    equal(c.query("SELECT gen,done FROM heads"), [(0, 0)], "head")
    c.mail.pages = {"": (["m1"], "")}
    c.mail.payloads["m1"] = nested(6)
    c.mail.raw[("m1", "ATTD")] = b"hello"
    equal(c.collect(q="from:six"), {"pages": 1, "messages": 1, "complete": True}, "six levels")
    digest = c.ok("digest", "--q", "from:six", "--first", "2")
    equal([(a["partId"], a["preview"]) for a in digest["attachments"]], [("1.1.1.1.1.1", "hello")], "the leaf")


def of_query(c, q, columns, table, order=""):
    return c.query(f"SELECT {columns} FROM {table} WHERE key LIKE '%{q}%'{order}")


def bad_cursors(c):
    """A page token that could not be sent back is refused before anything is
    stored."""
    c.put()
    for number, token in enumerate(("a\nb", "x" * 4097, 7)):
        q = f"from:bad{number}"

        def before(kind, name, request, token=token):
            if kind == "list":
                return json_reply({"messages": [{"id": "m1", "threadId": "t1"}], "nextPageToken": token})

        c.mail.before = before
        since = len(c.gmail.requests)
        c.refusal(c.observe(*gather(q=q)), "bad_response", 5)
        equal(c.paths(since)[1:], [list_target(q)], f"requests of token {number}")
        equal(of_query(c, q, "gen,done,cursor", "heads"), [(0, 0, "")], f"head of token {number}")
        equal(of_query(c, q, "id", "rows"), [], f"rows of token {number}")
        equal(of_query(c, q, "tok", "cursors"), [], f"cursors of token {number}")


def conflicting_threads(c):
    """One message cannot be in two threads. An equal repeat is read once."""
    c.put()
    c.mail.attach("m1", "1", "ATT1", b"hello")
    first = {"messages": [{"id": "m1", "threadId": "t1"}, {"id": "m1", "threadId": "t2"}]}
    across = {"": {"messages": [{"id": "m1", "threadId": "t1"}], "nextPageToken": "p2"},
              "p2": {"messages": [{"id": "m1", "threadId": "t2"}]}}
    for q, lists, stored in (("from:one", {"": first}, 0), ("from:two", across, 1)):
        def before(kind, name, request, lists=lists):
            if kind == "list":
                return json_reply(lists[name])

        c.mail.before = before
        since = len(c.gmail.requests)
        c.refusal(c.observe(*gather(q=q)), "duplicate", 5)
        equal(c.paths(since).count(detail_target("m1")), 1, f"{q}: one detail read")
        equal(of_query(c, q, "gen,done", "heads"), [(stored, 0)], f"{q}: head")
        equal(of_query(c, q, "id,thread", "rows"), [("m1", "t1")] * stored, f"{q}: rows")
        equal(len(of_query(c, q, "att", "attachments")), stored, f"{q}: attachments")

    c.mail.before = lambda kind, name, request: None
    c.mail.pages = {"": (["m1", "m1"], "p2"), "p2": (["m1"], "")}
    since = len(c.gmail.requests)
    equal(c.collect(q="from:same"), {"pages": 2, "messages": 1, "complete": True}, "equal repeats")
    equal(c.paths(since).count(detail_target("m1")), 1, "read once")
    equal(of_query(c, "from:same", "refs", "budgets"), [(3,)], "every reference is counted")


CASES = [not_signed_in, reads, default_account, rejected_token, rejected_twice, forbidden_kinds,
         expiry_in_collection, renewal_fails, budget, other_mailbox, mailbox_changes_in_page, long_ids,
         root_file, save_file, cancel, digest_offline, noko_cli, lease_moves_in_check, renewal_during_list,
         echoed_token, mime_depth, folded_mailbox_echo,
         folded_mime_echo, bad_cursors, conflicting_threads, padded_data]


def run_cases(driver, noko, directory, names=None, cases=None, make=None):
    """Runs the chosen cases; returns {name: Failure} of the failed ones.
    Another gate passes its own cases and its own kind of Case as make."""
    def setup():
        run = Run(driver, noko, directory)
        return lambda name: (make or Case)(run, name)
    return run_suite(cases or CASES, names, setup)


def main():
    self_test()
    driver, noko, directory, names = arguments(sys.argv[1:], __doc__)
    report(run_cases(driver, noko, directory, names), len(select(CASES, names)))


if __name__ == "__main__":
    main()
