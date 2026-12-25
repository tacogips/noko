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
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import threading
import time
import traceback
from urllib.parse import parse_qsl, quote, urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402

GOOGLE, GMAIL = "oauth2.googleapis.com", "gmail.googleapis.com"
PROCESS_LIMIT = 1800
P = "https://www.googleapis.com/auth/"
GMAIL_SCOPE = P + "gmail.readonly"
DOCS_SCOPE = P + "documents.readonly"
BASE = "/gmail/v1/users/me/"
QUERY = "from:ann"
ANN, BOB = "Ann@Example.test", "bob@example.test"


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


def encoded(text):
    return quote(text, safe="")


def fields(mask):
    return "fields=" + encoded(mask)


PART = "partId,filename,mimeType,body(attachmentId,size)"
# The root part and six nested levels.
DETAIL_MASK = "id,threadId,snippet,payload(" + PART + (",parts(" + PART) * 6 + ")" * 7
PROFILE_TARGET = BASE + "profile?" + fields("emailAddress,messagesTotal,threadsTotal,historyId")


def list_target(q, first=2, token=""):
    page = "&pageToken=" + encoded(token) if token else ""
    return (BASE + f"messages?maxResults={first}" + page + "&q=" + encoded(q) + "&"
            + fields("messages(id,threadId),nextPageToken"))


def detail_target(message):
    return BASE + f"messages/{message}?format=full&" + fields(DETAIL_MASK)


def attachment_target(message, key):
    return BASE + f"messages/{message}/attachments/{key}?" + fields("size,data")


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
            if name in self.threads and path == detail_target(name):
                return "detail", name, {"id": name, "threadId": self.threads[name], "snippet": "snip " + name,
                                        "payload": self.payloads[name]}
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
        for process in self.processes:
            if process.poll() is None:
                process.kill()
                process.wait(PROCESS_LIMIT)
        for server in self.servers:
            server.close()

    def environment(self, home=None):
        return {"HOME": str(home or self.dir), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin"}

    def start(self, operation, secrets=None, **values):
        self.calls += 1
        base = {"root": str(self.store), "folder": str(self.folder), "clock_file": str(self.clock),
                "roots": [str(p.ca_pem) for p in self.run.pki.values()],
                "grants": [{"host": GOOGLE, "port": self.google.port}, {"host": GMAIL, "port": self.gmail.port}]}
        base.update(values)
        path = self.dir / f"config-{self.calls}.json"
        path.write_text(json.dumps(base))
        process = subprocess.Popen([str(self.run.driver), operation, str(path)], cwd=self.dir, env=self.environment(),
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(process)
        if secrets:
            process.stdin.write(json.dumps(secrets).encode())
        process.stdin.close()
        process.stdin = None
        return process

    def finish(self, process, code=0):
        out, err = process.communicate(timeout=PROCESS_LIMIT)
        self.output += out + err
        require(process.returncode == code,
                f"exit {process.returncode}, want {code}: {(out + err).decode(errors='replace')[-800:]}")
        return out.decode(), err.decode()

    def put(self, account="google-personal", access="canary-access-0", scopes=GMAIL_SCOPE, state="active",
            expires_at=None):
        secrets = {"access": access, "refresh": "canary-refresh-0", "client_private": "canary-client-secret"}
        self.finish(self.start("put", secrets, account=account, scopes=scopes, state=state,
                               expires_at=expires_at or int(time.time()) + 3600))

    def noko(self, *args, code=0):
        return self.finish(self.start("gmail", args=list(args)), code)

    def ok(self, *args):
        """A successful run; returns the data of the one output line."""
        out, err = self.noko(*args)
        equal(err, "", "stderr of a success")
        require(out.endswith("\n") and out.count("\n") == 1, "one line: " + out)
        value = json.loads(out)
        equal(value["ok"], True, "ok")
        return value["data"]

    def fails(self, status, code, *args):
        """A failed run; returns stderr."""
        out, err = self.noko(*args, code=code)
        equal(out, '{"ok":false,"status":"%s"}\n' % status, "failure output")
        return err

    def collect(self, verb="collect", q=QUERY):
        return self.ok(verb, "--q", q, "--first", "2")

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


def login_line(account):
    return f"noko google auth login --account {account}"


# Cases.

def not_signed_in(c):
    def refused(account):
        err = c.fails("denied", 3, "profile", "--account", account)
        require(err.startswith("noko gmail: ") and err.count("\n") == 1, "one line: " + err)
        require(login_line(account) in err, "login command: " + err)
        c.fails("denied", 3, "collect", "--account", account, "--q", QUERY)

    refused("google-personal")  # no credential store at all
    c.put("docs", scopes=DOCS_SCOPE)
    c.put("rejected", state="rejected")
    c.put("revoked", state="revoked")
    for account in ("google-personal", "docs", "rejected", "revoked"):
        refused(account)
    equal((len(c.google.requests), len(c.gmail.requests)), (0, 0), "no request")
    require(not c.folder.exists(), "a folder was made without a sign-in")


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
            equal(bearer(request), "Bearer canary-access-w", "bearer")
            equal([v for k, v in request["headers"] if k.lower() == "host"], [GMAIL], "host")
    equal(len(c.google.requests), 0, "no refresh")
    require(not c.folder.exists(), "a read made a folder")


def default_account(c):
    c.put()
    c.put("work", access="canary-access-w")
    c.script = lambda request: json_reply({"messagesTotal": 1, "threadsTotal": 1})
    c.ok("profile")
    equal([bearer(r) for r in c.gmail.requests], ["Bearer canary-access-0"], "the default account")


def rejected_token(c):
    c.put()
    answers = iter([json_reply({"error": {"code": 401}}, 401), json_reply({"messagesTotal": 1, "threadsTotal": 1})])
    c.script = lambda request: next(answers)
    equal(c.ok("profile"), {"messagesTotal": 1, "threadsTotal": 1}, "profile")
    equal([bearer(r) for r in c.gmail.requests], ["Bearer canary-access-0", "Bearer canary-access-1"], "bearers")
    equal(c.paths(), [PROFILE_TARGET] * 2, "the same read")
    equal(len(c.google.requests), 1, "one refresh")
    request = c.google.requests[0]
    equal((request["method"], request["path"]), ("POST", "/token"), "token request")
    equal(dict(parse_qsl(request["body"].decode(), strict_parsing=True)),
          {"grant_type": "refresh_token", "refresh_token": "canary-refresh-0", "client_id": "fixture-client",
           "client_secret": "canary-client-secret"}, "refresh form")


def rejected_twice(c):
    c.put()
    c.script = lambda request: reply(401)
    err = c.fails("auth", 5, "profile")
    equal((len(c.gmail.requests), len(c.google.requests)), (2, 1), "one renewal")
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
    for status, answer, name, line in table:
        before = len(c.gmail.requests)
        c.script = lambda request, status=status, answer=answer: reply(status, answer)
        what = f"{status} {answer!r}"
        equal(c.fails(name, 5, "profile"), line, what)
        equal(len(c.gmail.requests), before + 1, "one request for " + what)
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
    equal([bearer(r) for r in c.gmail.requests],
          ["Bearer canary-access-0"] * 3 + ["Bearer canary-access-1"] * 4, "bearers")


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
    equal(c.collect(), {"pages": 2, "messages": 3, "complete": True}, "collection")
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
    err = c.fails("denied", 3, "collect", "--q", "from:bob", "--first", "2")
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
    err = c.fails("denied", 3, "collect", "--q", QUERY, "--first", "2")
    require("another mailbox" in err, err)
    equal(c.paths(), FIRST_RUN + [PROFILE_TARGET], "requests")
    equal(c.rows(), ["m1", "m2"], "page two is not stored")
    equal(c.query("SELECT gen,done FROM heads"), [(1, 0)], "head")


def long_ids(c):
    c.put()
    key = "A" * 700
    c.mail.pages = {"": (["m1"], "")}
    c.mail.attach("m1", "1", key, b"hello")
    equal(c.collect(), {"pages": 1, "messages": 1, "complete": True}, "collection")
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
    before = len(c.gmail.requests)
    c.script = lambda request: json_reply(data_of(b"other"))
    err = c.fails("invalid", 2, *args)
    equal(err, f"noko gmail: {json.dumps(str(path))} exists already. Nothing was changed.\n", "line")
    equal(len(c.gmail.requests), before, "nothing is downloaded")
    equal(path.read_bytes(), raw, "the file is left")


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


def noko_cli(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)

    def noko(code, *args):
        done = subprocess.run([str(c.run.noko), "gmail", *args], cwd=c.dir, env=c.environment(home),
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        c.output += done.stdout + done.stderr
        equal(done.returncode, code, " ".join(args) + ": " + done.stderr.decode(errors="replace")[-800:])
        return done.stdout.decode(), done.stderr.decode()

    out, _ = noko(0, "--help")
    require(out.startswith("usage: noko gmail "), out)
    out, err = noko(3, "profile")
    equal(out, '{"ok":false,"status":"denied"}\n', "a read without a sign-in")
    require(login_line("google-personal") in err, err)
    out, err = noko(2, "digest", "--q", QUERY)
    equal(out, '{"ok":false,"status":"invalid"}\n', "digest before a collection")
    equal(err, "noko gmail: This search was not collected yet. Use collect.\n", "line")
    equal(list(home.iterdir()), [], "nothing is created below HOME")


CASES = [not_signed_in, reads, default_account, rejected_token, rejected_twice, forbidden_kinds,
         expiry_in_collection, renewal_fails, budget, other_mailbox, mailbox_changes_in_page, long_ids,
         root_file, save_file, cancel, digest_offline, noko_cli]


def run_cases(driver, noko, directory, names=None, cases=None, make=None):
    """Runs the cases with at most two at once; returns {name: error} of the failed ones.
    Another gate passes its own cases and its own kind of Case as make."""
    run = Run(driver, noko, directory)
    chosen = [f for f in (cases or CASES) if names is None or f.__name__ in names]
    make = make or Case

    def one(case):
        start = time.monotonic()
        context = None
        try:
            context = make(run, case.__name__)
            case(context)
            context.scan()
            error = None
        except Exception:
            error = traceback.format_exc()
        finally:
            if context:
                context.close()
        print(f"{'ok  ' if error is None else 'FAIL'} {case.__name__} {time.monotonic() - start:.1f}s", flush=True)
        return case.__name__, error

    with ThreadPoolExecutor(2) as pool:
        return {name: error for name, error in pool.map(one, chosen) if error is not None}


def main():
    if len(sys.argv) < 5 or sys.argv[1] not in ("run", "case"):
        sys.exit(__doc__)
    driver, noko, directory = sys.argv[2:5]
    failed = run_cases(driver, noko, directory, sys.argv[5:] if sys.argv[1] == "case" else None)
    for name, error in failed.items():
        print(f"== {name}\n{error}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
