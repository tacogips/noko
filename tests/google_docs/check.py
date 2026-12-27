"""Gate for `noko gdocs` (docs/migration/noko-gdocs-read.md, section 9).

usage: check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Python plays Google and is the authority for what was sent. Expected values are
written by hand from section 5 of the design and the Rust reference at 3c7ee38.
Every secret starts with "canary-"; none may reach output or a file other than
the credential record. The TLS servers listen on 127.0.0.1 only. The shipped
noko never gets a credential record, because it would then contact Google.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests/connector_base"))
sys.path.append(str(ROOT / "tests/provider_transport/loopback_tls"))
from evidence import (arguments, collect, credit, form_pairs, hand, private_ended, private_exited, report,  # noqa: E402
                      require, run_suite, same, select, self_test, teardown)
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402

OAUTH, DOCS, SHEETS, DRIVE = "oauth2.googleapis.com", "docs.googleapis.com", "sheets.googleapis.com", "www.googleapis.com"
UPLOAD = "upload.googleapis.com"
APIS = (DOCS, SHEETS, DRIVE, UPLOAD)
PROCESS_LIMIT = 1800
P = "https://www.googleapis.com/auth/"
DOCS_SCOPE = P + "documents.readonly"
ALL_SCOPES = [DOCS_SCOPE, P + "spreadsheets.readonly", P + "drive.readonly"]
SECRETS = {"access": "canary-access-0", "refresh": "canary-refresh-0", "client_private": "canary-client-secret"}
LOGIN = "Run: noko google auth login --account google-personal"
# Named here so that no line a traceback shows holds a secret.
CANARY = b"canary-"
BEARER0, BEARER1, BEARER2 = ("Bearer canary-access-%d" % n for n in range(3))
OTHER_ACCESS = "canary-access-b"
REFRESH_FORM = [("grant_type", "refresh_token"), ("refresh_token", SECRETS["refresh"]), ("client_id", "fixture-client"),
                ("client_secret", SECRETS["client_private"])]

# The range of the route table: a space, "!", ":", "/", "?", "=" and "&".
RANGE, RANGE_ENCODED = "A 1!B2:C/3?x=1&y", "A%201%21B2%3AC%2F3%3Fx%3D1%26y"
TOKEN, TOKEN_ENCODED = "t+/=", "t%2B%2F%3D"
PAGING = ["--page-size", "5", "--page-token", TOKEN, "--page-all", "--max-pages", "2"]
PAGED = f"pageSize=5&pageToken={TOKEN_ENCODED}"
SHARED = "supportsAllDrives=true"
BODY = b'{"dataFilters":[{"a1Range":"A1"}]}\n'
SHEET = "/v4/spreadsheets/s1"
V = "/drive/v3"

# (words, options, host, method, target); INPUT stands for the input file.
ROUTES = [
    ("document get", ["--document-id", "d1", "--include-tabs-content", "true", "--suggestions-view-mode",
                      "SUGGESTIONS_INLINE"], DOCS, "GET",
     "/v1/documents/d1?includeTabsContent=true&suggestionsViewMode=SUGGESTIONS_INLINE"),
    ("spreadsheet get", ["--spreadsheet-id", "s1"], SHEETS, "GET", SHEET),
    ("spreadsheet get-by-data-filter", ["--spreadsheet-id", "s1", "--input-file", "INPUT"], SHEETS, "POST",
     SHEET + ":getByDataFilter"),
    ("values get", ["--spreadsheet-id", "s1", "--range", RANGE], SHEETS, "GET", f"{SHEET}/values/{RANGE_ENCODED}"),
    ("values batch-get", ["--spreadsheet-id", "s1", "--range", RANGE], SHEETS, "GET",
     f"{SHEET}/values:batchGet?ranges={RANGE_ENCODED}"),
    ("values batch-get-by-data-filter", ["--spreadsheet-id", "s1", "--input-file", "INPUT"], SHEETS, "POST",
     SHEET + "/values:batchGetByDataFilter"),
    ("developer-metadata get", ["--spreadsheet-id", "s1", "--metadata-id", "m1"], SHEETS, "GET",
     SHEET + "/developerMetadata/m1"),
    ("developer-metadata search", ["--spreadsheet-id", "s1", "--input-file", "INPUT"], SHEETS, "POST",
     SHEET + "/developerMetadata:search"),
    ("about get", [], DRIVE, "GET", V + "/about?fields=%2A"),
    ("changes start-token", ["--drive-id", "v1"], DRIVE, "GET", f"{V}/changes/startPageToken?driveId=v1&{SHARED}"),
    ("changes list", ["--drive-id", "v1", *PAGING], DRIVE, "GET",
     f"{V}/changes?driveId=v1&{PAGED}&{SHARED}&includeItemsFromAllDrives=true"),
    ("shared-drives list", ["--query", "a b&c", *PAGING], DRIVE, "GET", f"{V}/drives?q=a%20b%26c&{PAGED}"),
    ("shared-drives get", ["--drive-id", "v1"], DRIVE, "GET", V + "/drives/v1"),
    ("files list", ["--drive-id", "v1", "--query", "a b&c", *PAGING], DRIVE, "GET",
     f"{V}/files?driveId=v1&q=a%20b%26c&{PAGED}&corpora=drive&{SHARED}&includeItemsFromAllDrives=true"),
    ("files get", ["--file-id", "f1"], DRIVE, "GET", f"{V}/files/f1?{SHARED}"),
    ("files download", ["--file-id", "f1"], DRIVE, "GET", f"{V}/files/f1?{SHARED}&alt=media"),
    ("files export", ["--file-id", "f1", "--mime-type", "application/pdf"], DRIVE, "GET",
     V + "/files/f1/export?mimeType=application%2Fpdf"),
    ("permissions list", ["--file-id", "f1", *PAGING], DRIVE, "GET", f"{V}/files/f1/permissions?{PAGED}&{SHARED}"),
    ("permissions get", ["--file-id", "f1", "--permission-id", "p1"], DRIVE, "GET",
     f"{V}/files/f1/permissions/p1?{SHARED}"),
    ("comments list", ["--file-id", "f1", *PAGING], DRIVE, "GET", f"{V}/files/f1/comments?{PAGED}&fields=%2A"),
    ("comments get", ["--file-id", "f1", "--comment-id", "c1"], DRIVE, "GET", V + "/files/f1/comments/c1?fields=%2A"),
    ("replies list", ["--file-id", "f1", "--comment-id", "c1", *PAGING], DRIVE, "GET",
     f"{V}/files/f1/comments/c1/replies?{PAGED}&fields=%2A"),
    ("replies get", ["--file-id", "f1", "--comment-id", "c1", "--reply-id", "r1"], DRIVE, "GET",
     V + "/files/f1/comments/c1/replies/r1?fields=%2A"),
    ("revisions list", ["--file-id", "f1", *PAGING], DRIVE, "GET", f"{V}/files/f1/revisions?{PAGED}"),
    ("revisions get", ["--file-id", "f1", "--revision-id", "n1"], DRIVE, "GET", V + "/files/f1/revisions/n1"),
    ("revisions download", ["--file-id", "f1", "--revision-id", "n1"], DRIVE, "GET",
     V + "/files/f1/revisions/n1?alt=media"),
]
MEDIA = {"files download", "files export", "revisions download"}


def error_of(err):
    line = [x for x in err.decode().splitlines() if x.startswith('{"error"')]
    require(len(line) == 1, "one error line")
    return json.loads(line[0])["error"]


class Run:
    def __init__(self, driver, noko, directory):
        self.driver, self.noko = Path(driver).resolve(), Path(noko).resolve()
        self.dir = Path(directory).resolve()
        self.dir.mkdir(parents=True, mode=0o700, exist_ok=False)
        self.pki = {}
        for name in (OAUTH, *APIS):
            home = self.dir / ("pki-" + name)
            home.mkdir(mode=0o700)
            self.pki[name] = Pki.generate(home, domain=name)


class Case:
    def __init__(self, run, name):
        self.run = run
        self.dir = run.dir / name
        self.dir.mkdir(mode=0o700)
        self.store = self.dir / "store"
        self.calls = 0
        self.output = b""
        self.processes = []
        # What the fake Google answers; a case replaces these.
        self.api = lambda request: reply(body=b'{"ok":1}')
        self.tokens = 0
        self.servers = {}
        self.servers[OAUTH] = self.serve(OAUTH, self.answer_token)
        for host in APIS:
            self.servers[host] = self.serve(host, lambda request: self.api(request))

    def serve(self, host, script):
        return Server(*self.run.pki[host].leaves["good"], script=script)

    def answer_token(self, request):
        self.tokens += 1
        return reply(body=json.dumps({"access_token": f"canary-access-{self.tokens}", "expires_in": 3600}).encode())

    def close(self):
        teardown(self.processes, list(self.servers.values()), PROCESS_LIMIT)

    def requests(self):
        return [r for host in APIS for r in self.servers[host].requests]

    def connections(self):
        return sum(s.connections for s in self.servers.values())

    def environment(self, home=None):
        return {"HOME": str(home or self.dir), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin"}

    def start(self, operation, secrets=None, **values):
        self.calls += 1
        base = {"root": str(self.store), "roots": [str(p.ca_pem) for p in self.run.pki.values()],
                "grants": [{"host": host, "port": s.port} for host, s in self.servers.items()],
                "account": "google-personal"}
        base.update(values)
        path = self.dir / f"config-{self.calls}.json"
        path.write_text(json.dumps(base))
        payload = json.dumps(secrets).encode() if secrets else None  # fails before there is a child
        process = subprocess.Popen([str(self.run.driver), operation, str(path)], cwd=self.dir, env=self.environment(),
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return hand(self.processes, process, payload)

    def finish(self, process, code=0):
        out, err = collect(self.processes, process, PROCESS_LIMIT)
        self.output += out + err
        self.code = private_ended(process.returncode, out + err, code)
        if code is not None:
            private_exited(process.returncode, code, out + err)
        return out, err

    def put(self, scopes=ALL_SCOPES, state="active", expires_at=None):
        self.finish(self.start("put", SECRETS, scopes=" ".join(sorted(scopes)), state=state,
                               expires_at=int(time.time()) + 3600 if expires_at is None else expires_at))

    def gdocs(self, *args, code=0, **values):
        return self.finish(self.start("run", args=list(args), **values), code)

    def observe(self, *args, **values):
        """A run whose outcome the case judges itself; returns (exit, out, err)."""
        out, err = self.gdocs(*args, code=None, **values)
        return self.code, out, err

    def fails(self, args, code, name, text=None):
        """The command fails with this exit and error code and prints nothing."""
        return self.refusal(args, self.observe(*args), code, name, text)

    def refusal(self, args, ran, code, name, text=None):
        got, out, err = ran
        private_exited(got, code, out + err)
        same(out, b"", "output of a failure")
        error = error_of(err)
        require(error["code"] == name, "error code")
        if text is not None:
            require(text in error["message"], "error message")
        return error

    def answer(self, *actions):
        """The API answers with these replies in order; the last one repeats."""
        queue = list(actions)
        self.api = lambda request: queue.pop(0) if len(queue) > 1 else queue[0]

    def scan(self):
        everything = self.output
        for path in self.dir.rglob("*"):
            if path.is_file() and path.suffix != ".cred":
                everything += path.read_bytes()
        require(CANARY not in everything, "a secret or a server detail reached output or a file")

    def parts(self):
        return [p.name for p in self.dir.rglob("*.part")]


def bearers(server):
    return server.header_values("authorization")


def another_sign_in(c, scopes=ALL_SCOPES):
    """A new login of the same account with the same scopes and another token."""
    c.finish(c.start("put", dict(SECRETS, access=OTHER_ACCESS), scopes=" ".join(sorted(scopes)), state="active",
                     expires_at=int(time.time()) + 3600))


def drive_clock(c, scopes, *, no_expiry=False, refuse=False):
    c.put(scopes, expires_at=0 if no_expiry else 1_700_000_061)
    if refuse:
        c.servers[OAUTH].script = lambda request: reply(400, b'{"error":"invalid_grant"}')
    return c.dir / "clock"


def header(request, name):
    return [value for key, value in request["headers"] if key.lower() == name]


# None in an expected trace denotes a refresh. Other entries describe the
# method, target, bearer and body of a Drive request.
def drive_trace(c, expected):
    sent = sorted(((host, request) for host, server in c.servers.items() for request in server.requests),
                  key=lambda item: item[1]["time"])
    same(len(sent), len(expected), "Drive and OAuth request count")
    resources = []
    for (host, request), want in zip(sent, expected):
        route = (host, request["method"], request["path"])
        authorization = header(request, "authorization")
        if want is None:
            same(route, (OAUTH, "POST", "/token"), "refresh route")
            same(authorization, [], "no resource bearer on refresh")
            same(form_pairs(request["body"], "refresh grant"), REFRESH_FORM, "refresh grant")
        else:
            method, path, bearer, body = want
            same(route, (DRIVE, method, path), "Drive route")
            same(authorization, [bearer], "Drive bearer")
            same(request["body"], body, "Drive body")
            resources.append(request)
    return resources


def drive_result(c, args, ran, output, failure):
    if failure is None:
        same(ran, (0, output, b""), "complete Drive output")
    else:
        c.refusal(args, ran, *failure)
        same(len(ran[2].splitlines()), 1, "one line on failure")


def child_case(parent, name, scenario, *args, **kwargs):
    case = Case(parent.run, name)
    try:
        scenario(case, *args, **kwargs)
        case.scan()
    finally:
        case.close()


def drive_pages(c, continuation, *, fresh=False, no_expiry=False, swap=False, refuse=False, rejected=0, failure=None):
    clock = drive_clock(c, ALL_SCOPES, no_expiry=no_expiry, refuse=refuse)
    first, second = V + "/files", V + "/files?pageToken=a%2B%2F%3D%26b"
    page_one = b'{"nextPageToken":"a+/=&b","n":1}'
    page_two = b'{"n":2}'
    answers = iter([reply(401)] * rejected)

    def script(request):
        if request["path"] == first:
            if not fresh:
                clock.touch()
            if swap:
                another_sign_in(c)
            return reply(body=page_one)
        return next(answers, reply(body=page_two))

    c.api = script
    args = ["files", "list", "--page-all"]
    ran = c.observe(*args, clock_file=str(clock))
    drive_trace(c, [("GET", first, BEARER0, b""),
                    *(None if bearer is None else ("GET", second, bearer, b"") for bearer in continuation)])
    output = b'{"nextPageToken":null,"pages":[' + page_one + b',' + page_two + b']}\n'
    drive_result(c, args, ran, output, failure)


def page_fresh(c):
    drive_pages(c, [BEARER0], fresh=True)


def page_no_expiry(c):
    drive_pages(c, [BEARER0], no_expiry=True)


def page_due(c):
    drive_pages(c, [None, BEARER1])


def page_due_replaced(c):
    drive_pages(c, [], swap=True, failure=(4, "AUTH_REQUIRED", "replaced"))


def page_due_refused(c):
    drive_pages(c, [None], refuse=True, failure=(4, "AUTH_REQUIRED", LOGIN))


def page_due_401(c):
    drive_pages(c, [None, BEARER1, None, BEARER2], rejected=1)


def switched_on_page_two(c):
    """A second page is refused while another sign-in takes the account. No page
    is asked for with it, and no part of the list is printed."""
    c.put()

    def script(request):
        if "pageToken=" not in request["path"]:
            return reply(body=b'{"nextPageToken":"n"}')
        another_sign_in(c)
        return reply(401)

    c.api = script
    c.fails(["files", "list", "--page-all"], 4, "AUTH_REQUIRED", "replaced")
    same(bearers(c.servers[DRIVE]), [[BEARER0]] * 2, "no request of the other sign-in")
    same(len(c.servers[OAUTH].requests), 0, "no refresh of the other sign-in")


def routes(c):
    c.put()
    source = c.dir / "input.json"
    source.write_bytes(BODY)
    same(len(ROUTES), 26, "routes")
    # A range with a slash and nothing that a URL refuses: sent raw, it reaches
    # the wire as one more path segment.
    code, out, _ = c.observe("values", "get", "--spreadsheet-id", "s1", "--range", "A1/B2")
    sent = [r["path"] for r in c.servers[SHEETS].requests]
    credit(sent == [SHEET + "/values/A1%2FB2"],
           {"routes/values-get-slash/path": lambda: sent == [SHEET + "/values/A1/B2"]}, "the encoded range")
    same((code, out), (0, b'{"ok":1}\n'), "a range with a slash")
    for words, options, host, method, target in ROUTES:
        before = {h: len(c.servers[h].requests) for h in APIS}
        args = words.split() + [str(source) if x == "INPUT" else x for x in options]
        out, _ = c.gdocs(*args)
        if "--page-all" in options:
            same(out, b'{"nextPageToken":null,"pages":[{"ok":1}]}\n', words)
        elif words in MEDIA:
            same(out, b'{"ok":1}', words)
        else:
            same(out, b'{"ok":1}\n', words)
        same({h: len(c.servers[h].requests) - before[h] for h in APIS}, {h: int(h == host) for h in APIS},
              words + ": the one host")
        request = c.servers[host].requests[-1]
        same((request["method"], request["path"]), (method, target), words)
        headers = [(k.lower(), v) for k, v in request["headers"]]
        same([v for k, v in headers if k == "authorization"], [BEARER0], words + ": bearer")
        same([v for k, v in headers if k == "accept"], ["*/*" if words in MEDIA else "application/json"],
              words + ": accept")
        same(request["body"], BODY if method == "POST" else b"", words + ": body")
    same(c.servers[OAUTH].connections, 0, "no refresh")


def document(c):
    c.put()
    get = ["document", "get", "--document-id", "d1"]
    fixture = '{\n  "title": "D\u00e9",\n  "nextPageToken": "n",\n  "x": [1]\n}'.encode()
    c.answer(reply(body=fixture + b"\n\n"))
    out, err = c.gdocs(*get)
    same((out, err), (fixture + b"\n", b""), "the document as sent")
    for label, body in (("html", b"<!doctype html><title>x</title>"), ("array", b"[1]"), ("half", fixture[:20]),
                        ("trailing", b'{"a":1}{'), ("nul", b'{"a":1}\x00x')):
        c.answer(reply(body=body))
        c.fails(get, 5, "PROVIDER_RESPONSE_INVALID")


def pages(c):
    c.put()
    one = b'{"nextPageToken":"a+/=&b","n":1}'
    two = b'{"nextPageToken":"c2","n":2}'
    three = b'{"n":3}'
    listing = ["files", "list", "--page-all"]

    def sent(start):
        return [r["path"] for r in c.servers[DRIVE].requests[start:]]

    c.answer(reply(body=one), reply(body=two + b"\n"), reply(body=three))
    out, _ = c.gdocs(*listing)
    same(out, b'{"nextPageToken":null,"pages":[' + one + b"," + two + b"," + three + b"]}\n", "three pages")
    same(sent(0), [V + "/files", V + "/files?pageToken=a%2B%2F%3D%26b", V + "/files?pageToken=c2"], "cursors")

    c.answer(reply(body=one), reply(body=two), reply(body=three))
    code, out, _ = c.observe(*listing, "--max-pages", "2")
    limited = b'"pages":[' + one + b"," + two + b"]}\n"
    credit(out == b'{"nextPageToken":"c2",' + limited,
           {"pages/page-limit/cursor": lambda: (code, out, len(sent(3))) == (0, b'{"nextPageToken":null,' + limited, 2)},
           "the page limit keeps the cursor")
    same(code, 0, "exit of the page limit")
    same(len(sent(3)), 2, "two requests")

    c.answer(reply(body=three))
    c.gdocs(*listing, "--page-token", "first")
    same(sent(5), [V + "/files?pageToken=first"], "the first cursor")

    c.answer(reply(body=b'{"nextPageToken":"same"}'))
    c.fails(listing, 5, "PROVIDER_RESPONSE_INVALID")
    same(len(sent(6)), 2, "a repeated cursor ends after two requests")

    # The cursor that the command line gave is history too.
    for first, answers, max_pages, requests in (("X", [b"X"], "1", 1), ("X", [b"Y", b"X"], "2", 2)):
        start = len(c.servers[DRIVE].requests)
        c.answer(*[reply(body=b'{"nextPageToken":"' + token + b'"}') for token in answers])
        c.fails([*listing, "--page-token", first, "--max-pages", max_pages], 5, "PROVIDER_RESPONSE_INVALID")
        same(len(sent(start)), requests, "the first cursor came back")

    # A continuation that the command line or the URL would refuse is neither
    # followed nor returned. 8076 bytes make a URL of exactly 8128.
    longest = "a" * 8076
    start = len(c.servers[DRIVE].requests)
    c.answer(reply(body=b'{"nextPageToken":"' + longest.encode() + b'"}'), reply(body=three))
    c.gdocs(*listing)
    same(sent(start), [V + "/files", V + "/files?pageToken=" + longest], "the longest cursor")
    for label, token in (("one byte over", b"a" * 8077), ("slashes", b"/" * 3000), ("nul", b"a\\u0000b")):
        for limit in ([], ["--max-pages", "1"]):
            start = len(c.servers[DRIVE].requests)
            c.answer(reply(body=b'{"nextPageToken":"' + token + b'"}'), reply(body=three))
            c.fails([*listing, *limit], 5, "PROVIDER_RESPONSE_INVALID")
            same(sent(start), [V + "/files"], label + ": one request")

    c.answer(reply(body=b'{"nextPageToken":7}'))
    c.fails(listing, 5, "PROVIDER_RESPONSE_INVALID")
    escaped = b'{"nextPage\\u0054oken":"more"}'
    start = len(c.servers[DRIVE].requests)
    c.answer(reply(body=escaped), reply(body=three))
    out, _ = c.gdocs(*listing)
    same(out, b'{"nextPageToken":null,"pages":[' + escaped + b"," + three + b"]}\n", "escaped cursor pages")
    same(sent(start), [V + "/files", V + "/files?pageToken=more"], "escaped cursor requests")

    for duplicate in (b'{"nextPage\\u0054oken":"more","nextPageToken":"other"}',
                      b'{"nextPageToken":"more","nextPage\\u0054oken":"other"}'):
        start = len(c.servers[DRIVE].requests)
        c.answer(reply(body=duplicate))
        c.fails(listing, 5, "PROVIDER_RESPONSE_INVALID")
        same(sent(start), [V + "/files"], "duplicate cursor stops")

    nested = b'{"nested":{"nextPage\\u0054oken":"more"}}'
    start = len(c.servers[DRIVE].requests)
    c.answer(reply(body=nested))
    out, _ = c.gdocs(*listing)
    same(out, b'{"nextPageToken":null,"pages":[' + nested + b"]}\n", "nested cursor ignored")
    same(sent(start), [V + "/files"], "nested cursor requests")

    c.answer(reply(body=one), reply(500))
    c.fails(listing, 5, "PROVIDER_ERROR", "500")


def big_pages(c):
    """Eight pages near the largest reply come out whole, around them a null
    cursor or the escaped one that the page limit keeps."""
    c.put()
    listing = ["files", "list", "--page-all", "--max-pages", "8"]
    head, filler = b'{"nextPageToken":', b"a" * (8 * 1024 * 1024 - 96)
    for last, cursor in ((b"null", b"null"), (b'"\\""', b'"\\""')):
        pages = [head + (b'"c%d"' % i if i < 7 else last) + b',"x":"' + filler + b'"}' for i in range(8)]
        c.answer(*[reply(body=page) for page in pages])
        code, out, _ = c.observe(*listing)
        want = b'{"nextPageToken":' + cursor + b',"pages":[' + b",".join(pages) + b"]}\n"
        if last == b"null":
            same((code, out == want), (0, True), "a null cursor")
        else:
            credit((code, out == want) == (0, True),
                   {"big_pages/page-limit/cursor": lambda: (code, out) == (0, want.replace(cursor, b"null", 1))},
                   "the page limit keeps an escaped cursor")


def body(c):
    c.put()
    c.fails(["files", "list", "--query", "q" * 8192], 2, "INPUT_TOO_LARGE")
    same(c.connections(), 0, "a URL that is too long is not sent")
    source = c.dir / "input.json"
    filtered = ["values", "batch-get-by-data-filter", "--spreadsheet-id", "s1", "--input-file"]
    for words in (["spreadsheet", "get-by-data-filter"], ["values", "batch-get-by-data-filter"],
                  ["developer-metadata", "search"]):
        text = b'{ "dataFilters" : [ { "a1Range" : "' + words[-1].encode() + b'" } ] }\n'
        source.write_bytes(text)
        c.gdocs(*words, "--spreadsheet-id", "s1", "--input-file", str(source))
        request = c.servers[SHEETS].requests[-1]
        same((request["method"], request["body"]), ("POST", text), "the bytes of the file")
        same([v for k, v in request["headers"] if k.lower() == "content-type"], ["application/json"], "type")

    def nested(arrays):
        return b'{"a":' + b"[" * arrays + b"]" * arrays + b"}"

    def counted(items):
        # The object, the array and each item are values; the key is not.
        return b'{"a":[' + b",".join([b"0"] * items) + b"]}"

    for text in (nested(127), counted(16_382)):
        source.write_bytes(text)
        c.gdocs(*filtered, str(source))
        same(c.servers[SHEETS].requests[-1]["body"], text, "at the limit")

    connections = c.connections()
    for label, text, name in (("depth", nested(128), "INVALID_ARGUMENT"), ("nodes", counted(16_383), "INVALID_ARGUMENT"),
                              ("array", b"[1]", "INVALID_ARGUMENT"), ("empty", b"", "INVALID_ARGUMENT"),
                              ("not json", b"a=1", "INVALID_ARGUMENT"),
                              ("size", b'{"a":"' + b"x" * (8 * 1024 * 1024 - 7) + b'"}', "INPUT_TOO_LARGE")):
        source.write_bytes(text)
        c.fails([*filtered, str(source)], 2, name)
    source.write_bytes(BODY)
    link = c.dir / "link.json"
    link.symlink_to(source)
    pipe = c.dir / "pipe.json"
    os.mkfifo(pipe, 0o600)
    for path in (link, c.dir / "absent.json", c.dir):
        c.fails([*filtered, str(path)], 2, "INVALID_ARGUMENT")
    # Opening a pipe for reading must not wait for a writer.
    c.fails([*filtered, str(pipe)], 2, "INVALID_ARGUMENT")
    pipe.unlink()
    same(c.connections(), connections, "nothing was sent for a refused file")


DOWNLOAD = ["files", "download", "--file-id", "f1"]


def save(c):
    c.put()
    data = os.urandom(3 * 1024 * 1024)
    c.answer(reply(body=data))
    target = c.dir / "photo.bin"
    out, _ = c.gdocs(*DOWNLOAD, "--output", str(target))
    same(out, b'{"bytes":3145728}\n', "answer")
    same(hashlib.sha256(target.read_bytes()).hexdigest(), hashlib.sha256(data).hexdigest(), "the bytes")
    same(target.stat().st_mode & 0o7777, 0o600, "mode")

    connections = c.connections()
    target.write_bytes(b"old")
    again = [*DOWNLOAD, "--output", str(target)]
    ran = c.observe(*again)
    credit(ran[0] == 2 and target.read_bytes() == b"old",
           {"save/existing-target/replaced": lambda: ran[:2] == (0, b'{"bytes":3145728}\n')
            and target.read_bytes() == data}, "the file stayed")
    c.refusal(again, ran, 2, "OUTPUT_EXISTS", "--overwrite")
    link = c.dir / "link"
    link.symlink_to(c.dir / "elsewhere")
    folder = c.dir / "folder"
    folder.mkdir()
    for path in (link, folder):
        c.fails([*DOWNLOAD, "--output", str(path)], 2, "INVALID_ARGUMENT")
        c.fails([*DOWNLOAD, "--output", str(path), "--overwrite"], 2, "INVALID_ARGUMENT")
    require(link.is_symlink() and not (c.dir / "elsewhere").exists(), "the link was followed")
    same(c.connections(), connections, "nothing was sent")
    same(c.parts(), [], "part files")


def replace(c):
    c.put()
    target = c.dir / "file.bin"
    target.write_bytes(b"old")
    target.chmod(0o644)
    args = [*DOWNLOAD, "--output", str(target), "--overwrite"]
    c.answer(reply(body=b"new\x00\xff"))
    out, _ = c.gdocs(*args)
    same((out, target.read_bytes()), (b'{"bytes":5}\n', b"new\x00\xff"), "replaced")
    same(target.stat().st_mode & 0o7777, 0o600, "mode")

    target.write_bytes(b"old")
    for answer, extra, code, name in (
            (reply(body=b"x" * 100, cut_after=40), [], 5, "TRANSPORT_FAILURE"),
            (reply(404), [], 5, "NOT_FOUND"),
            (reply(body=b"x" * 11), ["--max-bytes", "10"], 5, "RESPONSE_LIMIT_EXCEEDED"),
            (reply(206, b"part"), [], 5, "PROVIDER_ERROR")):
        c.answer(answer)
        c.fails([*args, *extra], code, name)
        same(target.read_bytes(), b"old", name + ": the old bytes")
        same(c.parts(), [], name + ": part files")


def unreserved(c):
    """Without memory for the line of the saved file nothing is fetched: the
    target stays absent or as it was and nothing is printed."""
    c.put()
    c.answer(reply(body=b"new"))
    for existing in (False, True):
        target = c.dir / f"reserve-{existing}"
        if existing:
            target.write_bytes(b"old")
        args = [*DOWNLOAD, "--output", str(target), *(["--overwrite"] if existing else [])]
        sent = len(c.requests())
        code, out, err = c.observe(*args, fail_step="reserve")
        c.refusal(args, (code, out, err), 1, "MEMORY")
        if existing:
            same(target.read_bytes(), b"old", "the old bytes")
        else:
            require(not target.exists(), "a target appeared")
        same(len(c.requests()) - sent, 0, "no request")
        same(c.parts(), [], "part files")


def unsaved(c):
    """A download whose file cannot be sealed, named or made durable says which of
    these left the whole file at the target, sends once and leaves no part."""
    c.put()
    data = b"new\x00\xff"
    c.answer(reply(body=data))
    unsynced = ("The output file was written whole, but its folder could not be synced, so it may not survive "
                "a crash.")
    unwritten = "The output file could not be written."
    for step, visible, message in (("close", False, unwritten), ("publish", False, unwritten),
                                   ("sync_dir", True, unsynced)):
        for existing in (False, True):
            target = c.dir / f"{step}-{existing}"
            if existing:
                target.write_bytes(b"old")
            args = [*DOWNLOAD, "--output", str(target), *(["--overwrite"] if existing else [])]
            sent = len(c.requests())
            code, out, err = c.observe(*args, fail_step=step)
            error = c.refusal(args, (code, out, err), 5, "OUTPUT_FAILED")
            same(error["message"], message, step + ": message")
            if visible:
                same(target.read_bytes(), data, step + ": the new bytes")
            elif existing:
                same(target.read_bytes(), b"old", step + ": the old bytes")
            else:
                require(not target.exists(), step + ": a target appeared")
            same(len(c.requests()) - sent, 1, step + ": one request")
            same(c.parts(), [], step + ": part files")


def show(c):
    c.put()
    text = "h\u00e9llo\n\n".encode()
    c.answer(reply(body=text))
    out, _ = c.gdocs(*DOWNLOAD)
    same(out, text, "exact text")
    binary = b"\xff\xfe" + os.urandom(64)
    c.answer(reply(body=binary))
    ran = c.observe(*DOWNLOAD)
    credit(ran[:2] == (2, b""), {"show/binary/printed": lambda: ran[:2] == (0, binary)}, "binary is not shown")
    c.refusal(DOWNLOAD, ran, 2, "OUTPUT_REQUIRED", "--output")


def sizes(c):
    c.put()
    ten, eleven = b"0123456789", b"0123456789a"
    limit = [*DOWNLOAD, "--max-bytes", "10"]
    c.answer(reply(body=ten))
    same(c.gdocs(*limit)[0], ten, "ten bytes")
    out, _ = c.gdocs(*limit, "--output", str(c.dir / "ten"))
    same((out, (c.dir / "ten").read_bytes()), (b'{"bytes":10}\n', ten), "ten bytes saved")
    c.answer(reply(body=eleven))
    c.fails(limit, 5, "RESPONSE_LIMIT_EXCEEDED", "--max-bytes")
    c.fails([*limit, "--output", str(c.dir / "eleven")], 5, "RESPONSE_LIMIT_EXCEEDED", "--max-bytes")
    require(not (c.dir / "eleven").exists(), "a partial file")
    same(c.parts(), [], "part files")


def renewed(c):
    c.put()
    ok = reply(body=b'{"ok":1}')
    about = ["about", "get"]
    drive = c.servers[DRIVE]
    c.answer(reply(401), ok)
    same(c.gdocs(*about)[0], b'{"ok":1}\n', "after one 401")
    same(bearers(drive), [[BEARER0], [BEARER1]], "the renewed token")
    token = c.servers[OAUTH].requests
    same([(r["method"], r["path"]) for r in token], [("POST", "/token")], "one refresh")
    same(form_pairs(token[0]["body"], "grant"), REFRESH_FORM, "grant")

    c.answer(reply(body=b'{"nextPageToken":"n"}'), reply(401), reply(body=b"{}"))
    out, _ = c.gdocs("files", "list", "--page-all")
    same(out, b'{"nextPageToken":null,"pages":[{"nextPageToken":"n"},{}]}\n', "a 401 on page 2")
    same(bearers(drive)[2:], [[BEARER1], [BEARER1], [BEARER2]], "bearers of the list")

    c.answer(reply(401), reply(body=b"data"))
    target = c.dir / "out"
    c.gdocs(*DOWNLOAD, "--output", str(target))
    same(target.read_bytes(), b"data", "a 401 before a download")

    c.answer(reply(401))
    sent, refreshed = len(drive.requests), len(token)
    ran = c.observe(*about)
    delta = (len(drive.requests) - sent, len(token) - refreshed)
    credit(delta == (2, 1), {"renewed/always-refused/requests": lambda: ran[0] == 4 and delta == (3, 2)},
           "two requests and one refresh")
    c.refusal(about, ran, 4, "AUTH_REQUIRED", LOGIN)
    child_case(c, "page_due_two_401s", drive_pages, [None, BEARER1, None, BEARER2], rejected=2,
               failure=(4, "AUTH_REQUIRED", LOGIN))


def due(c):
    c.put(expires_at=int(time.time()) - 10)
    c.gdocs("about", "get")
    same(len(c.servers[OAUTH].requests), 1, "one refresh")
    same(bearers(c.servers[DRIVE]), [[BEARER1]], "renewed before the first request")


def statuses(c):
    c.put()

    def google_error(status, reason):
        return reply(status, json.dumps({"error": {"code": status, "message": "canary-detail",
                                                   "errors": [{"reason": reason}]}}).encode())

    def detail(status):
        return reply(status, b'{"error":{"message":"canary-detail"}}')

    rows = [(detail(400), 5, "PROVIDER_ERROR", "400"),
            (google_error(403, "insufficientPermissions"), 4, "SCOPE_MISMATCH", LOGIN + " --service drive:reader"),
            (google_error(403, "ACCESS_TOKEN_SCOPE_INSUFFICIENT"), 4, "SCOPE_MISMATCH", "drive:reader"),
            (google_error(403, "accessNotConfigured"), 4, "API_DISABLED", "Google Drive"),
            (google_error(403, "SERVICE_DISABLED"), 4, "API_DISABLED", "Google Drive"),
            (google_error(403, "fileNotDownloadable"), 2, "UNSUPPORTED_DOCUMENT", "files export --mime-type"),
            (google_error(403, "exportSizeLimitExceeded"), 5, "RESPONSE_LIMIT_EXCEEDED", None),
            (google_error(403, "rateLimitExceeded"), 5, "RATE_LIMITED", None),
            (google_error(403, "userRateLimitExceeded"), 5, "RATE_LIMITED", None),
            (google_error(403, "dailyLimitExceeded"), 5, "RATE_LIMITED", None),
            (google_error(403, "RATE_LIMIT_EXCEEDED"), 5, "RATE_LIMITED", None),
            (google_error(403, "forbidden"), 4, "ACCESS_DENIED", None),
            (reply(403, b"canary-detail"), 4, "ACCESS_DENIED", None),
            (reply(403, b"x" * (64 * 1024 + 1)), 4, "ACCESS_DENIED", None),
            (detail(404), 5, "NOT_FOUND", None),
            (detail(409), 3, "STALE_REMOTE_STATE", None),
            (detail(412), 3, "STALE_REMOTE_STATE", None),
            (detail(429), 5, "RATE_LIMITED", None),
            (detail(500), 5, "PROVIDER_ERROR", "500"),
            (reply(204), 5, "PROVIDER_ERROR", "204"),
            (reply(307, headers=[("Location", f"https://{DRIVE}/drive/v3/other")]), 5, "PROVIDER_ERROR", "307")]
    for answer, code, name, text in rows:
        c.answer(answer)
        sent = len(c.requests())
        c.fails(["files", "get", "--file-id", "f1"], code, name, text)
        same(len(c.requests()) - sent, 1, name + ": one request")
    c.answer(reply(200, b'{"a":"' + b"x" * (8 * 1024 * 1024) + b'"}'))
    c.fails(["about", "get"], 5, "RESPONSE_LIMIT_EXCEEDED")


def echo(c):
    c.put()
    escaped = b'{"a":"canary\\u002daccess\\u002d0"}'
    for body in (b'{"a":"canary-access-0"}', escaped, b'{"canary\\u002daccess-0":1}'):
        c.answer(reply(body=body))
        ran = c.observe("about", "get")
        if body == escaped:
            credit(ran[:2] == (2, b""), {"echo/escaped-value/printed": lambda: ran[:2] == (0, escaped + b"\n")},
                   "an escaped echo")
        c.refusal(["about", "get"], ran, 2, "REDACTION_FAILURE")
    c.answer(reply(body=b'{"nextPageToken":"n"}'), reply(body=escaped))
    c.fails(["files", "list", "--page-all"], 2, "REDACTION_FAILURE")
    for body in (b"text canary-access-0 text", escaped):
        c.answer(reply(body=body))
        c.fails(DOWNLOAD, 2, "REDACTION_FAILURE")


def sign_in(c):
    files = ["files", "list"]
    c.fails(files, 4, "AUTH_REQUIRED", LOGIN + " --service drive:reader")
    c.put([DOCS_SCOPE])
    error = c.fails(files, 4, "AUTH_REQUIRED", LOGIN + " --service drive:reader")
    same(error["message"], f'The Google account "google-personal" has not allowed drive:reader. {LOGIN} '
          "--service drive:reader", "missing scope")
    c.put(state="revoked")
    c.fails(files, 4, "AUTH_REQUIRED", "was revoked")
    same(c.connections(), 0, "nothing was sent")


def cancel(c):
    c.put()
    target = c.dir / "download"
    for name, args, answer in (
            ("json", ["about", "get"], reply(silent=True)),
            ("download", [*DOWNLOAD, "--output", str(target)], reply(body=b"x" * 100, trickle=0.5))):
        arrived = c.dir / f"arrived-{name}"
        seen = []

        def script(request, answer=answer, arrived=arrived, seen=seen):
            seen.append(time.monotonic())
            arrived.touch()
            return answer
        c.api = script
        out, err = c.gdocs(*args, code=130, cancel_file=str(arrived))
        require(time.monotonic() - seen[0] <= 2, "cancel duration")
        same((out, error_of(err)["code"]), (b"", "CANCELLED"), name)
    require(not target.exists(), "a cancelled download left the target")
    same(c.parts(), [], "part files")


def unread_output(c, home, args):
    """The shipped noko writes to a reader that is gone and then to a full pipe
    that does not block: a failed write, never a signal."""
    for label in ("closed", "full"):
        read, write = os.pipe()
        try:
            if label == "closed":
                os.close(read)
                read = None
            else:
                os.set_blocking(write, False)
                for size in (65536, 1):
                    try:
                        while True:
                            os.write(write, b"x" * size)
                    except BlockingIOError:
                        pass
            result = subprocess.run([str(c.run.noko), "gdocs", *args], cwd=c.dir, env=c.environment(home),
                                    stdin=subprocess.DEVNULL, stdout=write, stderr=subprocess.PIPE,
                                    timeout=PROCESS_LIMIT)
        finally:
            os.close(write)
            if read is not None:
                os.close(read)
        c.output += result.stderr
        private_exited(result.returncode, 5, result.stderr)
        same(error_of(result.stderr)["code"], "OUTPUT_FAILED", label + ": code")


def shipped(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)
    source = c.dir / "input.json"
    source.write_bytes(BODY)

    def noko(*args, code=0):
        result = subprocess.run([str(c.run.noko), "gdocs", *args], cwd=c.dir, env=c.environment(home),
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        c.output += result.stdout + result.stderr
        same(result.returncode, code, "exit of noko gdocs")
        return result.stdout, result.stderr

    for args in ([], ["--help"], ["-h"], ["help"]):
        require(b"noko gdocs document get --document-id ID" in noko(*args)[0], "help")
    out, err = noko("files", "shred", "--file-id", "f1", code=2)
    same((out, error_of(err)["code"]), (b"", "FORBIDDEN_COMMAND"), "an unknown command")
    same(error_of(noko("files", "get", code=2)[1])["code"], "INVALID_ARGUMENT", "usage")
    for words, options, _, _, _ in ROUTES:
        args = words.split() + [str(source) if x == "INPUT" else x for x in options]
        out, err = noko(*args, "--dry-run")
        same((out, err), (f'{{"command":"{words}","dryRun":true}}\n'.encode(), b""), words)
    unread_output(c, home, ["--help"])
    unread_output(c, home, ["about", "get", "--dry-run"])
    same((c.connections(), list(home.iterdir())), (0, []), "no store and no connection")
    out, err = noko("about", "get", code=4)
    error = error_of(err)
    same((out, error["code"]), (b"", "AUTH_REQUIRED"), "no sign-in")
    require(LOGIN + " --service drive:reader" in error["message"], "the command")
    same(list(home.iterdir()), [], "HOME stayed empty")


CASES = [routes, document, pages, big_pages, body, save, replace, unreserved, unsaved, show, sizes, renewed, switched_on_page_two, due, statuses,
         echo, sign_in, cancel, shipped, page_fresh, page_no_expiry, page_due, page_due_replaced, page_due_refused,
         page_due_401]


def run_cases(driver, noko, directory, names=None, cases=CASES):
    """Runs the chosen cases; returns {name: Failure} of the failed ones."""
    def setup():
        run = Run(driver, noko, directory)
        return lambda name: Case(run, name)
    return run_suite(cases, names, setup)


def main():
    self_test()
    driver, noko, directory, names = arguments(sys.argv[1:], __doc__)
    report(run_cases(driver, noko, directory, names), len(select(CASES, names)))


if __name__ == "__main__":
    main()
