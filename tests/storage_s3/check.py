"""Gate for `noko storage s3` (docs/migration/noko-s3-live.md, section 11).

usage: check.py source
       check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Python plays S3 and is the authority for what was sent: it checks every
signature with its own code from the raw request line and headers. Every secret
starts with "canary-"; none may reach output or a file other than the record and
the user's own key file. The TLS servers listen on 127.0.0.1 only.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, redirect_stdout
import datetime
import fcntl
import gzip
import hashlib
import hmac
import io
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from types import SimpleNamespace
from urllib.parse import parse_qsl, quote, unquote
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
sys.path.append(str(ROOT / "tests"))
import case_selection  # noqa: E402
import fixture_records  # noqa: E402
import job_record  # noqa: E402
import mutation_reasons  # noqa: E402
from mutation_reasons import intended  # noqa: E402
from pki import Pki  # noqa: E402
from server import Server  # noqa: E402

HOST, OTHER = "s3.fixture.test", "other.fixture.test"
ENDPOINT = "https://" + HOST
REGION, BUCKET = "us-east-1", "acme-data"
KEY_ID, SECRET = "AKIAFIXTURE", "canary-secret-key-0123456789"
CREDENTIAL = json.dumps({"version": 1, "active": {"accessKeyId": KEY_ID, "secretAccessKey": SECRET}}).encode()
MAX_OBJECT = 64 << 20
PROCESS_LIMIT = 1800
AUTHORIZATION = re.compile(r"AWS4-HMAC-SHA256 Credential=([^/,]+)/(\d{8})/([^/,]+)/s3/aws4_request,"
                           r"SignedHeaders=([a-z0-9;-]+),Signature=([0-9a-f]{64})")


MARK = b"canary-"
LEAKED = "a secret or the service's text reached output or a file"
CHUNK = 64 * 1024
REAP_LIMIT = 60
# Writes to one pipe before it counts as never filling.
FILL_CALLS = 4096
# The accounts the cases store a record under: in the store of a case and, for
# the shipped command, under HOME. "broken" holds junk and is read.
STORE_ACCOUNTS = ("reports", "narrow", "wide", "small", "second")
HOME_ACCOUNTS = ("reports",)


def redact(text):
    return re.sub(r"canary-[\w-]*", "[canary]", text)


def require(ok, what):
    if not ok:
        raise AssertionError(redact(what))


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r:.400}, want {want!r:.400}")


class WrongExit(AssertionError):
    """A command that ended with another status than the case wants. code is that
    of its error when it wrote nothing else than one well formed error line.
    streams is (stdout, stderr) of an unwanted exit 0 and never in the text."""

    def __init__(self, got, what, code=None, streams=None):
        super().__init__(redact(what))
        self.got, self.code, self.streams = got, code, streams


# The service.

def raw(status, body=b"", headers=(), length=None):
    """A whole response. length overrides the declared size; 204 declares none."""
    lines = [f"HTTP/1.1 {status} Reply", *headers]
    if status != 204:
        lines.append(f"Content-Length: {len(body) if length is None else length}")
    lines.append("Connection: close")
    return {"raw": ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1") + body}


def error_body(code):
    return (f'<?xml version="1.0" encoding="UTF-8"?><Error><Code>{code}</Code>'
            "<Message>canary-server-message</Message></Error>").encode()


def error(status, code, head=False):
    return raw(status, length=0) if head else raw(status, error_body(code))


def xml_text(value):
    return escape(value, {"\n": "&#10;", "\r": "&#13;", '"': "&quot;"})


def etag_of(body):
    return '"' + hashlib.md5(body).hexdigest() + '"'


def row_xml(key, size, etag):
    return (f"<Contents><Key>{xml_text(key)}</Key><LastModified>2026-01-01T00:00:00.000Z</LastModified>"
            f"<ETag>{xml_text(etag)}</ETag><Size>{size}</Size><StorageClass>STANDARD</StorageClass></Contents>")


def listing_xml(rows="", prefixes=(), max_keys=1000, truncated=False, token=None):
    body = ('<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
            f"<Name>{BUCKET}</Name><MaxKeys>{max_keys}</MaxKeys><IsTruncated>{str(truncated).lower()}</IsTruncated>")
    if token is not None:
        body += f"<NextContinuationToken>{xml_text(token)}</NextContinuationToken>"
    body += rows
    body += "".join(f"<CommonPrefixes><Prefix>{xml_text(p)}</Prefix></CommonPrefixes>" for p in prefixes)
    return (body + "</ListBucketResult>").encode()


def signature_fault(request):
    """Why the signature of this request is wrong, or None."""
    names = [k.lower() for k, _ in request["headers"]]
    if len(names) != len(set(names)):
        return "a repeated header"
    headers = {k.lower(): v for k, v in request["headers"]}
    found = AUTHORIZATION.fullmatch(headers.get("authorization", ""))
    if not found:
        return "the authorization form"
    key_id, date, region, signed, signature = found.groups()
    signed = signed.split(";")
    if (key_id, region) != (KEY_ID, REGION) or signed != sorted(signed):
        return "the scope or the order of the names"
    needed = {"host", "x-amz-content-sha256", "x-amz-date"} | ({"range", "if-match", "if-none-match"} & set(headers))
    if not needed <= set(signed) or not set(signed) <= set(headers):
        return "a header is not signed"
    if headers["host"] != HOST:
        return "the host"
    stamp = headers["x-amz-date"]
    when = datetime.datetime.strptime(stamp, "%Y%m%dT%H%M%SZ").replace(tzinfo=datetime.timezone.utc)
    if stamp[:8] != date or abs(when.timestamp() - time.time()) > 900:
        return "the date"
    payload = hashlib.sha256(request["body"]).hexdigest()
    if headers["x-amz-content-sha256"] != payload:
        return "the payload digest"
    path, _, query = request["path"].partition("?")
    if quote(unquote(path), safe="/-._~") != path:
        return "the path is not encoded once: " + path
    pairs = []
    for field in filter(None, query.split("&")):
        name, _, value = field.partition("=")
        if quote(unquote(value), safe="-._~") != value:
            return "the query is not encoded once: " + field
        pairs.append((name, value))
    canonical = "\n".join([
        request["method"], path, "&".join(f"{n}={v}" for n, v in sorted(pairs)),
        "".join(f"{n}:{headers[n]}\n" for n in signed), ";".join(signed), payload])
    to_sign = "\n".join(["AWS4-HMAC-SHA256", stamp, f"{date}/{region}/s3/aws4_request",
                         hashlib.sha256(canonical.encode()).hexdigest()])
    key = ("AWS4" + SECRET).encode()
    for part in (date, region, "s3", "aws4_request"):
        key = hmac.new(key, part.encode(), hashlib.sha256).digest()
    want = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    return None if hmac.compare_digest(want, signature) else "the signature"


def action_tag(action):
    """What the service did, in a few bytes: a digest names one exact reply
    without keeping it."""
    if action.get("silent"):
        return "silent"
    if action.get("close"):
        return "close"
    return ("cut " if action.get("cut") else "sent ") + hashlib.sha256(action["raw"]).hexdigest()


class S3(Server):
    """One bucket in a dictionary. override(request) may answer instead."""

    def __init__(self, cert, key):
        self.objects = {}
        self.failures = []
        self.override = None
        self.exchanges = []  # (request, action_tag of its answer)
        super().__init__(cert, key, script=self.answer)

    def put(self, key, body, encoding=None):
        self.objects[key] = {"body": body, "encoding": encoding}

    def _read(self, conn):
        # An upload of 64 MiB must not be joined piece by piece into new bytes.
        data = bytearray()
        while (end := data.find(b"\r\n\r\n")) < 0:
            got = conn.recv(65536)
            if not got:
                return None
            data += got
        lines = bytes(data[:end]).decode("latin-1").split("\r\n")
        body = data[end + 4:]
        method, path, _ = lines[0].split(" ", 2)
        headers = [tuple(part.strip() for part in line.split(":", 1)) for line in lines[1:]]
        length = next((int(v) for k, v in headers if k.lower() == "content-length"), 0)
        while len(body) < length:
            got = conn.recv(65536)
            if not got:
                break
            body += got
        return {"method": method, "path": path, "headers": headers, "body": bytes(body)}

    def _answer(self, conn, request):
        with self.lock:
            self.requests.append(request)
        try:
            action = self.script(request)
        except Exception:
            self.failures.append(traceback.format_exc())
            return
        tag = action_tag(action)
        with self.lock:
            self.exchanges.append((request, tag))
        if action.get("silent"):
            self.stop.wait(15)
            return
        if action.get("close"):
            return
        conn.sendall(action["raw"])
        if action.get("cut"):
            return
        try:
            conn.unwrap()
        except (OSError, ssl.SSLError, ValueError):
            pass

    def answer(self, request):
        fault = signature_fault(request)
        if fault:
            self.failures.append(fault)
            return error(403, "SignatureDoesNotMatch")
        if self.override:
            action = self.override(request)
            if action is not None:
                return action
        return self.serve(request)

    def serve(self, request):
        method, (path, _, query) = request["method"], request["path"].partition("?")
        bucket, _, name = path[1:].partition("/")
        head = method == "HEAD"
        if unquote(bucket) != BUCKET:
            return error(404, "NoSuchBucket", head)
        headers = {k.lower(): v for k, v in request["headers"]}
        if not name:
            if head:
                return raw(200, length=0)
            return self.listing(dict(parse_qsl(query, keep_blank_values=True, strict_parsing=True)))
        key = unquote(name, errors="strict")
        found = self.objects.get(key)
        if method == "PUT":
            if headers.get("if-none-match") == "*" and found:
                return error(412, "PreconditionFailed")
            if "if-match" in headers and (not found or headers["if-match"] != etag_of(found["body"])):
                return error(412, "PreconditionFailed")
            self.put(key, request["body"])
            return raw(200, headers=[f"ETag: {etag_of(request['body'])}"])
        if method == "DELETE":
            self.objects.pop(key, None)
            return raw(204)
        if not found:
            return error(404, "NoSuchKey", head)
        body = found["body"]
        etag = etag_of(body)
        fields = [f"ETag: {etag}"]
        if found["encoding"]:
            fields.append(f"Content-Encoding: {found['encoding']}")
        if "if-match" in headers and headers["if-match"] != etag:
            return error(412, "PreconditionFailed", head)
        if headers.get("if-none-match") in (etag, "*"):
            return raw(304, headers=fields, length=0)
        if head:
            return raw(200, headers=fields, length=len(body))
        if "range" in headers:
            first, last = (int(x) for x in headers["range"].removeprefix("bytes=").split("-"))
            if first >= len(body):
                return error(416, "InvalidRange")
            last = min(last, len(body) - 1)
            fields.append(f"Content-Range: bytes {first}-{last}/{len(body)}")
            return raw(206, body[first:last + 1], fields)
        return raw(200, body, fields)

    def listing(self, query):
        require(query.get("list-type") == "2", "list-type")
        prefix, delimiter = query.get("prefix", ""), query.get("delimiter", "")
        limit, token = int(query["max-keys"]), query.get("continuation-token")
        entries = []
        for key in sorted(k for k in self.objects if k.startswith(prefix)):
            rest = key[len(prefix):]
            if delimiter and delimiter in rest:
                common = prefix + rest.split(delimiter)[0] + delimiter
                if ("prefix", common) not in entries:
                    entries.append(("prefix", common))
            else:
                entries.append(("key", key))
        # The token has bytes that need escaping in a query.
        start = int(token.rsplit(" ", 1)[1]) if token else 0
        page = entries[start:start + limit]
        truncated = start + limit < len(entries)
        rows = "".join(row_xml(k, len(self.objects[k]["body"]), etag_of(self.objects[k]["body"]))
                       for kind, k in page if kind == "key")
        return raw(200, listing_xml(rows, [p for kind, p in page if kind == "prefix"], limit, truncated,
                                    f"page +/= {start + limit}" if truncated else None))


# What may not leak, and who owns a child.

class Marks:
    """Looks for the mark in one stream after another as if they were joined,
    holding only the bytes a mark can straddle. examined counts what was read."""

    def __init__(self):
        self.tail, self.examined = b"", 0

    def feed(self, data):
        keep = len(MARK) - 1
        edge = self.tail + data[:keep]
        found = MARK in edge or MARK in data
        self.tail = data[-keep:] if len(data) >= keep else edge[-keep:]
        self.examined += len(data)
        require(not found, LEAKED)

    def file(self, path):
        with path.open("rb") as stream:
            while chunk := stream.read(CHUNK):
                self.feed(chunk)


def reap(process, entry, limit):
    """Kills a child that still runs, waits for it within limit, closes its pipes
    and records how it ended. No step is skipped because an earlier one raised.
    Returns (its end is known, the first error of the cleanup)."""
    errors = []

    def attempt(action):
        try:
            return action()
        except subprocess.TimeoutExpired:
            return None  # the end stays unknown
        except Exception as error:
            errors.append(error)
            return None

    state = attempt(process.poll)
    if state is None:
        attempt(process.kill)
        state = attempt(lambda: process.wait(timeout=limit))
    for stream in (process.stdin, process.stdout, process.stderr):
        if stream:
            attempt(stream.close)
    entry["exit"] = "unconfirmed" if state is None else state
    return state is not None, errors[0] if errors else None


@contextmanager
def owned(process, entry, limit=REAP_LIMIT):
    """The child and its pipes, from spawn to reap. A failure of the block stays
    the failure, whatever the child does afterwards. After a block that did not
    fail, an unconfirmed end or a failed cleanup is the failure."""
    failed = True
    try:
        yield process
        failed = False
    finally:
        ended, error = reap(process, entry, limit)
        if not failed:
            require(ended, "the end of the child is not confirmed")
            if error:
                raise error


# The runner.

class Run:
    def __init__(self, driver, noko, directory, record):
        self.record = record
        self.driver, self.noko = Path(driver).resolve(), Path(noko).resolve()
        self.dir = Path(directory).resolve()
        self.dir.mkdir(parents=True, mode=0o700, exist_ok=False)
        home = self.dir / "pki-s3"
        home.mkdir(mode=0o700)
        self.pki = Pki.generate(home, domain=HOST)


class Case:
    def __init__(self, run, name):
        self.run, self.name = run, name
        self.dir = run.dir / name
        self.dir.mkdir(mode=0o700)
        self.store = self.dir / "store"
        self.calls = 0
        self.marks = Marks()
        self.spawn = subprocess.run  # replaced only by the self test
        self.exempt = set()
        self.servers = []
        self.server = self.serve()

    def serve(self, leaf="good"):
        server = S3(*self.run.pki.leaves[leaf])
        self.servers.append(server)
        return server

    def close(self):
        """Every server gets one close, whatever another does, and none of its
        threads may outlive it. Returns the failures."""
        problems = []
        for server in self.servers:
            try:
                server.close()
                require(not any(thread.is_alive() for thread in (server.acceptor, *server.threads)),
                        "a server thread did not end")
            except Exception:
                problems.append(redact(traceback.format_exc()))
        return problems

    def environment(self, home=None):
        return {"HOME": str(home or self.dir), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin"}

    def clean(self, *streams):
        """Before any output is decoded or formatted, with a fixed text."""
        for stream in streams:
            self.marks.feed(stream)

    def s3(self, *args, stdin=b"", code=0, server=None, grants=(), cancel_file="", read_mark=""):
        """Runs one command of the driver; returns (stdout bytes, stderr text)."""
        self.calls += 1
        config = {"root": str(self.store), "roots": [str(self.run.pki.ca_pem)],
                  "grants": [{"host": HOST, "port": (server or self.server).port}, *grants],
                  "args": list(args), "cancel_file": str(cancel_file), "read_mark": str(read_mark)}
        path = self.dir / f"config-{self.calls}.json"
        path.write_text(json.dumps(config))
        argv = [str(self.run.driver), str(path)]
        with self.run.record.command(argv) as entry:
            result = self.spawn(argv, input=stdin, cwd=self.dir, env=self.environment(),
                                capture_output=True, timeout=PROCESS_LIMIT)
            entry["exit"] = result.returncode
        self.clean(result.stdout, result.stderr)
        if result.returncode != code:
            raise WrongExit(result.returncode, f"{args[:1]}: exit {result.returncode}, want {code}: "
                            + (result.stdout + result.stderr)[-800:].decode(errors="replace"),
                            classified(result.stdout, result.stderr),
                            (result.stdout, result.stderr) if result.returncode == 0 else None)
        return result.stdout, result.stderr.decode()

    def ok(self, *args, **values):
        """A command that succeeds with one JSON line."""
        out, err = self.s3(*args, **values)
        equal(err, "", "standard error")
        require(out.endswith(b"\n") and out.count(b"\n") == 1, f"one line: {out[:200]!r}")
        return json.loads(out)

    def fails(self, code, name, *args, **values):
        """A command that fails: nothing on standard output, one error line."""
        out, err = self.s3(*args, code=code, **values)
        equal(out, b"", "standard output")
        equal(error_of(err)["code"], name, f"error of {args}")

    def get(self, key, *args, account="reports", **values):
        out, err = self.s3("get", "--account", account, "--key", key, *args, **values)
        equal(err, "", "standard error")
        return out

    def put(self, key, body, *args, account="reports", **values):
        return self.ok("put", "--account", account, "--key", key, *args, stdin=body, **values)

    def login(self, account="reports", prefix="reports/", allow="read,write,delete", extra=(), code=0, **values):
        args = ["login", "--account", account, "--endpoint", ENDPOINT, "--region", REGION, "--bucket", BUCKET,
                "--allow", allow, f"--prefix={prefix}", *extra]
        if code:
            return self.fails(code, "CONFIG", *args, stdin=CREDENTIAL, **values)
        equal(self.ok(*args, stdin=CREDENTIAL, **values), {"status": "ok", "account": account}, "login")

    def record_path(self, account="reports"):
        return self.store / "s3" / f"{account}.cred"

    def scan(self):
        """Every file of the case but its records and the key file of the user,
        joined to what the streams already held."""
        home = self.dir / "home" / ".noko" / "nokoapp" / "credentials"
        kept = (fixture_records.expected(self.store, "s3", STORE_ACCOUNTS)
                | fixture_records.expected(home, "s3", HOME_ACCOUNTS) | self.exempt)
        for path in fixture_records.to_scan(self.dir, kept):
            self.marks.file(path)


def error_of(err):
    lines = err.splitlines()
    require(len(lines) == 1 and lines[0].startswith('{"error"'), "one error line: " + err[-400:])
    return json.loads(lines[0])["error"]


def classified(out, err):
    """The code of a failed command, or None when its streams are not nothing and
    one error line."""
    if out:
        return None
    try:
        return error_of(err.decode())["code"]
    except (AssertionError, ValueError, KeyError, TypeError):
        return None


def exchanged(c, before, request, action):
    """True when since before the service took exactly this (method, path, body)
    and answered it with action."""
    new = c.server.exchanges[before:]
    return len(new) == 1 and (new[0][0]["method"], new[0][0]["path"], new[0][0]["body"]) == request \
        and new[0][1] == action_tag(action)


# Cases.

def outputs_held(c):
    """The attributes of the case that hold an output as large as an object."""
    return [name for name, value in vars(c).items()
            if any(isinstance(item, (bytes, str)) and len(item) >= MAX_OBJECT
                   for item in (value if isinstance(value, (tuple, list)) else (value,)))]


def round_trip(c):
    c.login()
    every = bytes(range(256))
    for key, body in (("reports/all", every), ("reports/none", b""),
                      ("reports/limit", (every * (MAX_OBJECT // 256))[:MAX_OBJECT])):
        line = c.put(key, body)
        equal(line, {"key": key, "size": len(body), "etag": etag_of(body)}, "put")
        require(line["etag"].startswith('"') and line["etag"].endswith('"'), "the ETag keeps its quotes")
        equal(c.server.objects[key]["body"] == body, True, "the stored bytes of " + key)
        equal(c.ok("head", "--account", "reports", "--key", key), line, "head")
        equal(c.get(key) == body, True, "the bytes of " + key)
        equal(outputs_held(c), [], "the output of the get is retained")
    # The largest object was read back and the history holds none of its reply.
    require(all(isinstance(tag, str) and len(tag) < 80 for _, tag in c.server.exchanges), "a reply is retained")
    equal(c.ok("check", "--account", "reports"), {"status": "ok", "account": "reports", "bucket": BUCKET}, "check")
    equal(c.ok("delete", "--account", "reports", "--key", "reports/all"), {"status": "ok", "key": "reports/all"},
          "delete")
    c.fails(1, "NOT_FOUND", "get", "--account", "reports", "--key", "reports/all")
    c.fails(1, "NOT_FOUND", "head", "--account", "reports", "--key", "reports/all")


def odd_keys(c):
    c.login()
    keys = ["reports/日本 a+b%&=.txt", "reports//x", "reports/a/", "reports/" + "k" * (1024 - len("reports/")),
            "reports/line\nbreak"]
    for number, key in enumerate(keys):
        body = f"body {number}".encode()
        equal(c.put(key, body)["key"], key, "the key of put")
        equal(c.get(key), body, "get")
    equal(sorted(c.server.objects), sorted(keys), "the keys the service decoded")
    listed = c.ok("list", "--account", "reports")
    equal([row["key"] for row in listed["objects"]], sorted(keys), "the listed keys")


def pages(c):
    c.login()
    for number in range(1, 6):
        c.server.put(f"reports/p{number}", b"x" * number)
    before = len(c.server.requests)
    seen, sizes, cursor = [], [], []
    while True:
        page = c.ok("list", "--account", "reports", "--limit", "2", *cursor)
        seen += [row["key"] for row in page["objects"]]
        sizes.append(len(page["objects"]))
        if page["nextCursor"] is None:
            break
        cursor = ["--cursor", page["nextCursor"]]
        require(len(sizes) < 4, "too many pages")
    equal(sizes, [2, 2, 1], "page sizes")
    equal(seen, [f"reports/p{n}" for n in range(1, 6)], "every key once")
    equal([r["method"] for r in c.server.requests[before:]], ["GET"] * 3, "one request per page")
    for key in ("reports/d/x", "reports/d/y", "reports/e/z"):
        c.server.put(key, b"")
    page = c.ok("list", "--account", "reports", "--delimiter", "/")
    equal([row["key"] for row in page["objects"]], [f"reports/p{n}" for n in range(1, 6)], "objects beside folders")
    equal(page["commonPrefixes"], ["reports/d/", "reports/e/"], "folders")
    equal(page["objects"][0], {"key": "reports/p1", "size": 1, "etag": etag_of(b"x")}, "a row")


# Answers to a get of bytes 1-2 of b"data" that are each refused. Only the
# second is a well formed 206, for other bytes.
WRONG_RANGES = (raw(200, b"data"),
                raw(206, b"da", ["Content-Range: bytes 0-1/4"]),
                raw(206, b"at", ["Content-Range: bytes 1-2/2"]))


def other_range_accepted(c, before, streams):
    """True when since before the command asked once for bytes 1-2 of reports/a,
    got the 206 for bytes 0-1 and wrote its two bytes as a success."""
    new = c.server.exchanges[before:]
    if len(new) != 1 or streams != (b"da", b""):
        return False
    request, tag = new[0]
    return ((request["method"], request["path"]) == ("GET", f"/{BUCKET}/reports/a")
            and [value for name, value in request["headers"] if name.lower() == "range"] == ["bytes=1-2"]
            and tag == action_tag(WRONG_RANGES[1]))


def ranges(c):
    c.login()
    c.server.put("reports/a", b"data")
    equal(c.get("reports/a", "--range", "1-2"), b"at", "a range")
    equal(c.get("reports/a", "--range", "2-99"), b"ta", "a range past the end")
    for number, answer in enumerate(WRONG_RANGES):
        c.server.override = lambda request, answer=answer: answer
        before = len(c.server.exchanges)
        # Row 1 is a 206 for other bytes, which only the range comparison refuses.
        with intended("wrong_range_accepted" if number == 1 else None, WrongExit,
                      lambda e: e.got == 0 and other_range_accepted(c, before, e.streams)):
            c.fails(1, "RANGE", "get", "--account", "reports", "--key", "reports/a", "--range", "1-2")


def conditions(c):
    c.login()
    etag = c.put("reports/a", b"one")["etag"]
    c.fails(1, "PRECONDITION", "put", "--account", "reports", "--key", "reports/a", "--if-none-match", "*",
            stdin=b"two")
    c.fails(1, "PRECONDITION", "put", "--account", "reports", "--key", "reports/a", "--if-match", '"zz"', stdin=b"two")
    equal(c.server.objects["reports/a"]["body"], b"one", "unchanged")
    c.fails(1, "NOT_MODIFIED", "get", "--account", "reports", "--key", "reports/a", "--if-none-match", etag)
    equal(c.get("reports/a", "--if-match", etag), b"one", "if-match holds")
    c.put("reports/a", b"two", "--if-match", etag)
    equal(c.server.objects["reports/a"]["body"], b"two", "replaced")


def scope(c):
    c.login()
    c.login("narrow", allow="read")
    before = c.server.connections
    mark = c.dir / "input-was-read"
    # The defect sends the request for a key outside the prefix, which the empty
    # bucket does not have.
    sent = len(c.server.exchanges)
    with intended("outside_prefix_sent", WrongExit,
                  lambda e: (e.got, e.code) == (1, "NOT_FOUND")
                  and exchanged(c, sent, ("GET", f"/{BUCKET}/outside/x", b""), error(404, "NoSuchKey"))):
        c.fails(4, "ACCESS", "get", "--account", "reports", "--key", "outside/x")
    c.fails(4, "ACCESS", "head", "--account", "reports", "--key", "reports/")
    c.fails(4, "ACCESS", "delete", "--account", "narrow", "--key", "reports/x")
    c.fails(4, "ACCESS", "put", "--account", "narrow", "--key", "reports/x", stdin=b"data", read_mark=mark)
    c.fails(4, "ACCESS", "put", "--account", "reports", "--key", "private/x", stdin=b"data", read_mark=mark)
    c.fails(4, "ACCESS", "list", "--account", "reports", "--prefix=")
    c.fails(4, "ACCESS", "list", "--account", "reports", "--prefix", "rep")
    equal(c.server.connections, before, "a refused command reaches no service")
    require(not mark.exists(), "a refused put read its input")


def destination_drift(c):
    """A put reads its input for one destination. The account is replaced while
    the driver waits for it: nothing may be signed for the new one."""
    elsewhere = "https://" + OTHER

    def login(endpoint=ENDPOINT, bucket=BUCKET, replace=False):
        args = ["login", "--account", "reports", "--endpoint", endpoint, "--region", REGION, "--bucket", bucket,
                "--allow", "read,write,delete", "--prefix=reports/", *(["--replace"] if replace else [])]
        equal(c.ok(*args, stdin=CREDENTIAL), {"status": "ok", "account": "reports"}, "login")

    def replaced_bucket():
        login(bucket="other-data", replace=True)

    def replaced_endpoint():
        login(endpoint=elsewhere, replace=True)

    def recreated():
        # Generation 1 again, with another destination.
        equal(c.ok("logout", "--account", "reports"), {"status": "ok", "account": "reports"}, "logout")
        login(bucket="other-data")

    def unchanged():
        pass

    for change in (replaced_bucket, replaced_endpoint, recreated, unchanged):
        if c.record_path().exists():
            c.ok("logout", "--account", "reports")
        login()
        c.server.objects.clear()
        second = c.serve()
        before = c.server.connections
        mark = c.dir / f"input-{change.__name__}"
        c.calls += 1
        config = {"root": str(c.store), "roots": [str(c.run.pki.ca_pem)],
                  "grants": [{"host": HOST, "port": c.server.port}, {"host": OTHER, "port": second.port}],
                  "args": ["put", "--account", "reports", "--key", "reports/a"], "cancel_file": "",
                  "read_mark": str(mark)}
        path = c.dir / f"config-{c.calls}.json"
        path.write_text(json.dumps(config))
        argv = [str(c.run.driver), str(path)]
        with c.run.record.command(argv) as entry:
            process = subprocess.Popen(argv, cwd=c.dir, env=c.environment(),
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            with owned(process, entry):
                deadline = time.monotonic() + PROCESS_LIMIT
                while not mark.exists():
                    require(time.monotonic() < deadline and process.poll() is None, "the input was not asked for")
                    time.sleep(0.01)
                change()
                out, err = process.communicate(b"data", timeout=PROCESS_LIMIT)
        c.clean(out, err)
        if change is unchanged:
            equal((process.returncode, err), (0, b""), "an unchanged account")
            equal(c.server.objects["reports/a"]["body"], b"data", "stored")
            continue
        equal((process.returncode, out), (5, b""), change.__name__)
        equal(error_of(err.decode())["code"], "TEMPORARY", change.__name__)
        equal((c.server.connections - before, second.connections, c.server.objects), (0, 0, {}),
              change.__name__ + ": no request and no change")


def unbound_cursor_followed(c, before, streams):
    """True when since before one listing continued the first one's token under
    the limit 2, and its page was written as a success."""
    new = c.server.exchanges[before:]
    if len(new) != 1:
        return False
    request, tag = new[0]
    path, _, query = request["path"].partition("?")
    want = {"list-type": "2", "prefix": "reports/", "max-keys": "2", "continuation-token": "page +/= 1"}
    if (request["method"], path) != ("GET", f"/{BUCKET}") \
            or sorted(parse_qsl(query, keep_blank_values=True)) != sorted(want.items()) \
            or tag != action_tag(c.server.listing(want)):
        return False
    if streams is None:
        return False
    out, err = streams
    if err or not out.endswith(b"\n") or out.count(b"\n") != 1:
        return False
    try:
        line = json.loads(out)
        return ([row["key"] for row in line["objects"]], line["commonPrefixes"], line["nextCursor"]) \
            == (["reports/p/2"], [], None)
    except (ValueError, KeyError, TypeError):
        return False


def cursor_binding(c):
    c.login()
    c.login("wide", prefix="")
    for key in ("reports/p/1", "reports/p/2"):
        c.server.put(key, b"")
    cursor = c.ok("list", "--account", "reports", "--limit", "1")["nextCursor"]
    equal(c.ok("list", "--account", "reports", "--limit", "1", "--cursor", cursor)["objects"][0]["key"],
          "reports/p/2", "the same listing")
    before = c.server.connections
    for number, args in enumerate((["--account", "reports", "--limit", "2"],
                                   ["--account", "reports", "--limit", "1", "--prefix", "reports/p"],
                                   ["--account", "reports", "--limit", "1", "--delimiter", "/"],
                                   ["--account", "wide", "--limit", "1", "--prefix", "reports/"])):
        # A foreign cursor that is followed answers with a page and exit 0.
        sent = len(c.server.exchanges)
        with intended("foreign_cursor_accepted" if number == 0 else None, WrongExit,
                      lambda e: e.got == 0 and unbound_cursor_followed(c, sent, e.streams)):
            c.fails(2, "USAGE", "list", *args, "--cursor", cursor)
    equal(c.server.connections, before, "a foreign cursor reaches no service")


def service_errors(c):
    c.login()
    c.server.put("reports/a", b"data")
    reads = [(403, "AccessDenied", 4, "ACCESS"), (403, "SignatureDoesNotMatch", 4, "ACCESS"),
             (400, "ExpiredToken", 4, "ACCESS"), (404, "NoSuchBucket", 1, "NO_BUCKET"),
             (404, "NoSuchKey", 1, "NOT_FOUND"), (400, "AuthorizationHeaderMalformed", 3, "CONFIG"),
             (301, "PermanentRedirect", 3, "CONFIG"), (412, "PreconditionFailed", 1, "PRECONDITION"),
             (416, "InvalidRange", 1, "RANGE"), (409, "OperationAborted", 5, "TEMPORARY"),
             (429, "SlowDown", 5, "TEMPORARY"), (500, "InternalError", 5, "TEMPORARY"),
             (503, "SlowDown", 5, "TEMPORARY"), (400, "InvalidRequest", 1, "REJECTED")]
    for status, code, exit_code, name in reads:
        c.server.override = lambda request, a=error(status, code): a
        c.fails(exit_code, name, "get", "--account", "reports", "--key", "reports/a")
    # A definite refusal of a write is not an unknown result.
    for status, code, exit_code, name in ((403, "AccessDenied", 4, "ACCESS"), (404, "NoSuchBucket", 1, "NO_BUCKET"),
                                          (409, "OperationAborted", 5, "TEMPORARY"),
                                          (400, "InvalidRequest", 1, "REJECTED")):
        c.server.override = lambda request, a=error(status, code): a
        c.fails(exit_code, name, "put", "--account", "reports", "--key", "reports/a", stdin=b"new")
    large = raw(403, error_body("AccessDenied") + b" " * (70 * 1024))
    c.server.override = lambda request: large
    c.fails(4, "ACCESS", "get", "--account", "reports", "--key", "reports/a")
    c.server.override = lambda request: raw(404, length=0)
    c.fails(1, "NO_BUCKET", "check", "--account", "reports")


def lost_answer(c):
    c.login()
    c.server.put("reports/a", b"data")

    def cut(request):
        return {"raw": b"HTTP/1.1 200 Reply\r\nContent-Length: 10\r\nConnection: close\r\n\r\nabc", "cut": True}

    for verb in ("put", "delete"):
        for mode in ("closed", "500", "cut", "cancel"):
            values, flag = {}, c.dir / f"cancel-{verb}"

            def silent(request):
                flag.touch()
                return {"silent": True}

            if mode == "cancel":
                values["cancel_file"] = flag
            c.server.override = {"closed": lambda request: {"close": True},
                                 "500": lambda request: error(500, "InternalError"),
                                 "cut": cut, "cancel": silent}[mode]
            before, sent = len(c.server.requests), len(c.server.exchanges)
            # A hidden loss reports the closed connection as a definite failure:
            # exit 5 as temporary, or 1 as a bad response.
            with intended("lost_write_reported_definite" if (verb, mode) == ("put", "closed") else None,
                          WrongExit,
                          lambda e: (e.got, e.code) in ((1, "BAD_RESPONSE"), (5, "TEMPORARY"))
                          and exchanged(c, sent, ("PUT", f"/{BUCKET}/reports/a", b"new"), {"close": True})):
                c.fails(6, "UNKNOWN_RESULT", verb, "--account", "reports", "--key", "reports/a",
                        stdin=b"new" if verb == "put" else b"", **values)
            equal(len(c.server.requests) - before, 1, f"{verb} {mode}: one request")


def reads_repeat(c):
    c.login()
    c.server.put("reports/a", b"data")
    answers = [error(503, "SlowDown")]
    c.server.override = lambda request: answers.pop() if answers else None
    before = len(c.server.requests)
    equal(c.get("reports/a"), b"data", "the second attempt")
    equal(len(c.server.requests) - before, 2, "two requests")
    c.server.override = lambda request: error(503, "SlowDown")
    before = len(c.server.requests)
    c.fails(5, "TEMPORARY", "get", "--account", "reports", "--key", "reports/a")
    equal(len(c.server.requests) - before, 3, "three requests")


def limits(c):
    c.login("small", extra=["--max-bytes", "10"])
    before = c.server.connections
    c.fails(1, "LIMIT", "put", "--account", "small", "--key", "reports/a", stdin=b"x" * 11)
    equal(c.server.connections, before, "an input above the limit reaches no service")
    c.put("reports/ten", b"x" * 10, account="small")
    c.server.put("reports/eleven", b"x" * 11)
    c.fails(1, "LIMIT", "get", "--account", "small", "--key", "reports/eleven")
    equal(c.ok("head", "--account", "small", "--key", "reports/eleven")["size"], 11, "head has no limit")


def redirect(c):
    c.login()
    second = c.serve()
    c.server.override = lambda request: raw(307, headers=[f"Location: https://{OTHER}/{BUCKET}/reports/a"])
    c.fails(3, "CONFIG", "get", "--account", "reports", "--key", "reports/a",
            grants=[{"host": OTHER, "port": second.port}])
    equal(second.connections, 0, "a redirect is not followed")


def bad_pages(c):
    c.login()
    for key in ("reports/sub/1", "reports/sub/2"):
        c.server.put(key, b"")
    listing = ["list", "--account", "reports", "--prefix", "reports/sub/", "--limit", "1"]
    cursor = c.ok(*listing)["nextCursor"]
    good = row_xml("reports/sub/1", 0, '"e"')
    pages_ = [listing_xml(good).replace(b"?>", b"?><!DOCTYPE x>", 1),
              listing_xml(row_xml("reports/other", 0, '"e"')),
              listing_xml(good + row_xml("reports/sub/2", 0, '"e"')),
              listing_xml(good, truncated=True)]
    for page in pages_:
        c.server.override = lambda request, a=raw(200, page): a
        c.fails(1, "BAD_RESPONSE", *listing)

    def same_token(request):
        sent = dict(parse_qsl(request["path"].partition("?")[2]))["continuation-token"]
        return raw(200, listing_xml(good, truncated=True, token=sent))

    c.server.override = same_token
    c.fails(1, "BAD_RESPONSE", *listing, "--cursor", cursor)
    long_continuations(c)


def long_continuations(c):
    """A page whose next request could not be sent is refused with no cursor. The
    target is the path, "?" and the query of at most 8,000 bytes."""
    c.login("wide", prefix="", allow="read")
    prefix = "\u3042" * 300
    listing = ["list", "--account", "wide", "--prefix", prefix, "--limit", "1"]
    fixed = len(f"/{BUCKET}?list-type=2&prefix=&max-keys=1&continuation-token=") + len(quote(prefix, safe="-._~"))
    room = 8000 - fixed
    plus, plain = divmod(room, 3)
    exact = "+" * plus + "a" * plain
    equal(fixed + len(quote(exact, safe="-._~")), 8000, "the arithmetic of the case")
    require(len(exact) + 1 <= 2048, "a token within its own limit")
    row = row_xml(prefix + "1", 0, '"e"')

    def answers(token):
        def script(request):
            sent = dict(parse_qsl(request["path"].partition("?")[2], keep_blank_values=True))
            if "continuation-token" in sent:
                return raw(200, listing_xml(row_xml(prefix + "2", 0, '"e"')))
            return raw(200, listing_xml(row, truncated=True, token=token))
        return script

    for name, token in (("far past the limit", "+" * 2048), ("one byte past", exact + "a")):
        c.server.override = answers(token)
        before = len(c.server.requests)
        c.fails(1, "LIMIT", *listing)
        equal(len(c.server.requests) - before, 1, name + ": nothing more is asked")
    c.server.override = answers(exact)
    cursor = c.ok(*listing)["nextCursor"]
    before = len(c.server.requests)
    equal(c.ok(*listing, "--cursor", cursor)["objects"][0]["key"], prefix + "2", "the continuation")
    equal([len(q["path"]) for q in c.server.requests[before:]], [8000], "one request at the limit")


def stored_gzip(c):
    c.login()
    packed = gzip.compress(b"hello hello hello", mtime=0)
    c.server.put("reports/z.gz", packed, "gzip")
    equal(c.get("reports/z.gz"), packed, "the stored bytes")
    equal(c.ok("head", "--account", "reports", "--key", "reports/z.gz")["size"], len(packed), "head")
    c.server.put("reports/br", b"xx", "br")
    c.fails(1, "BAD_RESPONSE", "get", "--account", "reports", "--key", "reports/br")


def accounts(c):
    c.login()
    path = c.record_path()
    equal(path.stat().st_mode & 0o777, 0o600, "record mode")

    def record():
        return dict(line.split(" ", 1) for line in path.read_text().split("\n") if " " in line)

    fields = record()
    equal((fields["generation"], fields["state"], fields["subject"], fields["scopes"], fields["access"],
           fields["expires-at"], fields["refresh"], fields["client-private"]),
          ("1", "active", f"noko-s3 1 {ENDPOINT} {REGION} {KEY_ID}",
           f"read,write,delete {MAX_OBJECT} {BUCKET} reports/", SECRET, "0", "", ""), "record")
    stored = path.read_bytes()
    c.login(code=3)
    equal(path.read_bytes(), stored, "an existing account is not touched")
    c.login(extra=["--replace"])
    equal(record()["generation"], "2", "replaced")
    c.login("second", prefix="", allow="read")
    broken = c.record_path("broken")
    broken.write_text("junk\n")
    broken.chmod(0o600)

    def ready(name, prefix, allow):
        return {"account": name, "state": "ready", "endpoint": ENDPOINT, "region": REGION, "bucket": BUCKET,
                "prefix": prefix, "allow": allow, "maxBytes": MAX_OBJECT}

    equal(c.ok("accounts"), {"accounts": [{"account": "broken", "state": "unreadable"},
                                          ready("reports", "reports/", ["read", "write", "delete"]),
                                          ready("second", "", ["read"])]}, "accounts")
    equal(c.ok("logout", "--account", "reports"), {"status": "ok", "account": "reports"}, "logout")
    require(not path.exists(), "the record is gone")
    c.fails(3, "CONFIG", "get", "--account", "reports", "--key", "reports/a")
    c.fails(3, "CONFIG", "logout", "--account", "reports")
    equal(c.server.connections, 0, "account commands use no network")


def certificate(c):
    c.login()
    for leaf in ("expired", "wrong_san", "unknown_ca"):
        server = c.serve(leaf)
        c.fails(3, "CONFIG", "get", "--account", "reports", "--key", "reports/a", server=server)
        equal(server.requests, [], leaf + ": no request")


def shipped(c):
    """The real command. It runs no object command, so nothing resolves a name."""
    home = c.dir / "home"
    home.mkdir(mode=0o700)

    def noko(*args, code=0, stdin=subprocess.DEVNULL):
        argv = [str(c.run.noko), *args]
        with c.run.record.command(argv) as entry:
            result = subprocess.run(argv, stdin=stdin, cwd=c.dir, env=c.environment(home),
                                    capture_output=True, timeout=PROCESS_LIMIT)
            entry["exit"] = result.returncode
        c.clean(result.stdout, result.stderr)
        equal(result.returncode, code, f"noko {args}: {result.stderr[-400:]!r}")
        return result.stdout, result.stderr.decode()

    for args in ((), ("--help",), ("-h",)):
        out, _ = noko("storage", "s3", *args)
        require(out.startswith(b"usage:") and b"chmod 600" in out, "help")
    equal(error_of(noko("storage", "s3", "copy", code=2)[1])["code"], "USAGE", "usage")
    require(not (home / ".noko").exists(), "help and usage touch nothing")

    key = c.dir / "key.json"
    key.write_bytes(CREDENTIAL)
    c.exempt.add(key)
    login = ("storage", "s3", "login", "--account", "reports", "--endpoint", ENDPOINT, "--region", REGION,
             "--bucket", BUCKET)
    key.chmod(0o644)
    with key.open("rb") as stream:
        equal(error_of(noko(*login, code=3, stdin=stream)[1])["code"], "CONFIG", "a file others can read")
    with Pair(pty.openpty) as ends:
        equal(error_of(noko(*login, code=3, stdin=ends.second)[1])["code"], "CONFIG", "typed input")
    record = home / ".noko/nokoapp/credentials/s3/reports.cred"
    require(not record.exists(), "a refused login saves nothing")
    key.chmod(0o600)
    with key.open("rb") as stream:
        out, _ = noko(*login, stdin=stream)
    equal(json.loads(out), {"status": "ok", "account": "reports"}, "login")
    equal(record.stat().st_mode & 0o777, 0o600, "record mode")
    out, _ = noko("storage", "s3", "accounts")
    equal([(a["account"], a["state"], a["allow"]) for a in json.loads(out)["accounts"]],
          [("reports", "ready", ["read"])], "accounts")
    out, _ = noko("storage", "s3", "logout", "--account", "reports")
    equal(json.loads(out), {"status": "ok", "account": "reports"}, "logout")
    out, _ = noko("storage", "--help")
    require(b"noko storage s3 --help" in out, "the local help names the command")
    stalled_output(c, noko, login, key, home)


class Pair:
    """Both ends of a new pipe or terminal, owned from the moment they exist.
    Each is closed exactly once, whatever the body or another close did."""

    def __init__(self, make=os.pipe, close=os.close):
        self.make, self.shut, self.held = make, close, []

    def __enter__(self):
        self.first, self.second = self.make()
        self.held = [self.first, self.second]
        return self

    def close(self, end):
        self.held.remove(end)  # never tried again, whatever close says
        self.shut(end)

    def __exit__(self, kind, value, trace):
        failed = []
        while self.held:
            try:
                self.close(self.held[0])
            except BaseException as error:
                failed.append(error)
        primary = value if value is not None else failed.pop(0) if failed else None
        for error in failed:
            primary.add_note(f"close: {error!r}")
        if value is None and primary is not None:
            raise primary


def saturate(writer, write=os.write, blocking=os.set_blocking):
    """Fills the pipe until not one more byte is taken and returns how many
    were. Blocking again."""
    blocking(writer, False)
    filled, calls = 0, 0
    for size in (65536, 4096, 512, 1):
        while True:
            require(calls < FILL_CALLS, "the pipe never filled")
            calls += 1
            try:
                wrote = write(writer, bytes(size))
            except BlockingIOError:
                break
            require(wrote > 0, "the pipe took nothing")
            filled += wrote
    blocking(writer, True)
    return filled


@contextmanager
def saturated(make=os.pipe, close=os.close, write=os.write, blocking=os.set_blocking):
    """A pipe with no room left, as (Pair, filler bytes)."""
    with Pair(make, close) as ends:
        yield ends, saturate(ends.second, write, blocking)


def nonblocking(fd):
    return bool(fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_NONBLOCK)


def taken(c, reader):
    """Every byte the pipe still holds, scanned before anything looks at it."""
    os.set_blocking(reader, False)
    got = bytearray()
    while select.select([reader], [], [], 0)[0]:
        chunk = os.read(reader, 65536)
        if not chunk:
            break
        got += chunk
    c.clean(bytes(got))
    return got


def await_write(process, fd):
    """Until the child has made this descriptor nonblocking, which it does only
    while it writes to it."""
    deadline = time.monotonic() + PROCESS_LIMIT
    while not nonblocking(fd):
        require(process.poll() is None and time.monotonic() < deadline, "the child did not write")
        time.sleep(0.01)


def stalled_output(c, noko, login, key, home):
    """The command's own writer against pipes that are not read."""
    with key.open("rb") as stream:
        noko(*login, stdin=stream)
    bad_cursor = ("storage", "s3", "list", "--account", "reports", "--cursor", "x")
    help_args = ("storage", "s3", "--help")
    want_help, _ = noko(*help_args)

    def start(argv, stdin=subprocess.DEVNULL, out=subprocess.DEVNULL, err=subprocess.DEVNULL):
        return subprocess.Popen([str(c.run.noko), *argv], stdin=stdin, stdout=out, stderr=err,
                                cwd=c.dir, env=c.environment(home))

    def finish(process, code, what):
        equal(process.wait(timeout=REAP_LIMIT), code, what)

    def commands():
        job = f"{c.run.dir.name}/shipped"
        return [entry for entry in c.run.record.commands if entry["job"] == job]

    recorded = len(commands())

    # A diagnostic that nobody reads ends at its deadline, or at once on a signal.
    # SIGTERM arrives after the input, so it cancels and does not end the process.
    for name, send in (("stalled diagnostic", False), ("cancelled diagnostic", True)):
        with saturated() as (ends, _):
            reader, writer = ends.first, ends.second
            with c.run.record.command([str(c.run.noko), *bad_cursor]) as entry:
                with owned(start(bad_cursor, err=writer), entry) as process:
                    await_write(process, writer)
                    began = time.monotonic()
                    if send:
                        process.send_signal(signal.SIGTERM)
                    finish(process, 2, name)
                    if send:
                        require(time.monotonic() - began < 6, name + ": waited after the signal")
            taken(c, reader)
            require(not nonblocking(writer), name + ": flags")

    # Before the input is complete a signal ends the process, flags restored first.
    with saturated() as (ends, _):
        reader, writer = ends.first, ends.second
        with c.run.record.command([str(c.run.noko), *help_args]) as entry:
            with owned(start(help_args, out=writer), entry) as process:
                await_write(process, writer)
                process.send_signal(signal.SIGTERM)
                finish(process, -signal.SIGTERM, "a signal before the input")
        taken(c, reader)
        require(not nonblocking(writer), "a signal before the input: flags")

    # Room for part of the text only: the rest leaves as the reader takes it.
    with saturated() as (ends, filled):
        reader, writer = ends.first, ends.second
        first = os.read(reader, 700)
        c.clean(first)
        with c.run.record.command([str(c.run.noko), *help_args]) as entry:
            with owned(start(help_args, out=writer), entry) as process:
                await_write(process, writer)
                want = filled - len(first) + len(want_help)
                got = bytearray()
                os.set_blocking(reader, False)
                deadline = time.monotonic() + 60
                while len(got) < want and time.monotonic() < deadline:
                    if select.select([reader], [], [], 0.1)[0]:
                        got += os.read(reader, 65536)
                finish(process, 0, "a partial write")
        c.clean(bytes(got))
        got += taken(c, reader)  # anything beyond the text
        equal(bytes(got[-len(want_help):]), want_help, "the whole text")
        equal(len(got), want, "nothing but the filler before it")
        require(not nonblocking(writer), "a partial write: flags")

    # A refused result of a change is a failure and the change is made once.
    record = home / ".noko/nokoapp/credentials/s3/reports.cred"

    def generation():
        return int(dict(line.split(" ", 1) for line in record.read_text().split("\n") if " " in line)["generation"])

    before = generation()
    with Pair() as ends:
        ends.close(ends.first)
        writer = ends.second
        with key.open("rb") as stream:
            with c.run.record.command([str(c.run.noko), *login, "--replace"]) as entry:
                replacing = start((*login, "--replace"), stdin=stream, out=writer, err=subprocess.PIPE)
                with owned(replacing, entry) as process:
                    _, err = process.communicate(timeout=60)
        c.clean(err)
        equal((process.returncode, error_of(err.decode())["code"]), (1, "OUTPUT"), "a lost reader")
        equal(generation(), before + 1, "one change")
        require(not nonblocking(writer), "a lost reader: flags")

    # One command a start, under its fixed name and with how the child ended.
    equal([(entry["command"], entry["exit"]) for entry in commands()[recorded:]],
          [("noko storage s3", code) for code in (2, 2, -signal.SIGTERM, 0, 1)], "the command records")


CASES = [round_trip, odd_keys, pages, ranges, conditions, scope, destination_drift, cursor_binding, service_errors, lost_answer,
         reads_repeat, limits, redirect, bad_pages, stored_gzip, accounts, certificate, shipped]
EXCLUSIVE = (destination_drift,)


def report_case(run, record, label, case, slots=1, make=Case):
    """One case as it is reported: its job, its files, what its service saw and
    a failure that repeats no secret. The files are scanned once, also when the
    case did not get that far. The service's faults are read after its close.
    Returns (name, failure or None)."""
    start = time.monotonic()
    context, fault, due, causes = None, None, True, []
    with record.job(f"{run.dir.name}/{case.__name__}", label, slots=slots) as entry:
        try:
            context = make(run, case.__name__)
            case(context)
            due = False
            context.scan()
        except Exception as error:
            entry["failure"] = job_record.category(error)
            fault = redact(traceback.format_exc())
            causes.append(mutation_reasons.reason_of(error))
            if context and due:
                try:
                    context.scan()
                except Exception:
                    fault += redact(traceback.format_exc())
                    causes.append(None)
        finally:
            if context:
                problems = context.close()
                late = [seen for server in context.servers for seen in server.failures]
                if late:
                    problems.append(redact(f"the service saw a wrong request: {late}"))
                if problems:
                    entry.setdefault("failure", "error")
                    fault = "\n".join(([fault] if fault else []) + problems)
                    causes += [None] * len(problems)
    print(f"{'ok  ' if fault is None else 'FAIL'} {case.__name__} {time.monotonic() - start:.1f}s", flush=True)
    return case.__name__, None if fault is None else mutation_reasons.Report(fault, causes)


def show(failed):
    for name, fault in failed.items():
        print(f"--- {name}\n{fault}")


def mismatch(mutant, expected, failed):
    """The diagnostic of a seeded defect that did not fail exactly as expected."""
    return redact(f"mutant {mutant} failed {mutation_reasons.causes(failed)}, expected {expected}: {failed}")


def run_cases(driver, noko, directory, names=None, record=None, label="clean"):
    """Runs the cases with at most two commands at once; returns {name: error} of
    the failed ones."""
    chosen = case_selection.select(CASES, names)
    if record is None:
        with job_record.recording("s3-cases", Path(directory) / "jobs.json") as record:
            return run_cases(driver, noko, directory, names, record, label)
    run = Run(driver, noko, directory, record)

    def one(case, slots=1):
        return report_case(run, record, label, case, slots)

    with ThreadPoolExecutor(job_record.LIMIT) as pool:
        results = list(pool.map(one, [f for f in chosen if f not in EXCLUSIVE]))
    # These keep one command paused while others run, so each takes both slots.
    results += [one(f, job_record.LIMIT) for f in chosen if f in EXCLUSIVE]
    failed = {name: fault for name, fault in results if fault is not None}
    return {**failed, **case_selection.completion(chosen, [name for name, _ in results])}


# Source rules.

def source_rules():
    paths = sorted(p for p in (ROOT / "odin/connectors/s3").glob("*.odin") if not p.name.endswith("_test.odin"))
    require(paths, "no sources")
    config = 'MUTANT :: #config(S3_MUTANT, "")'
    defined = 0
    for path in paths:
        text = path.read_text()
        for used in re.findall(r"\bhttp\.(\w+)", text):
            require(used in ("Field", "Method"), f"{path.name} uses http.{used}")
        defined += text.count(config)
        rest = text.replace(config, "")
        for banned in ("core:net", "core:os", "get_env", "S3_MUTANT"):
            require(banned not in rest, f"{path.name} contains {banned}")
    equal(defined, 1, "one define")
    print("source rules hold", flush=True)


class Child:
    """A child that records what was asked of it and refuses an unbounded wait."""

    def __init__(self, late=None, refuses=False, broken=False):
        self.stdin, self.stdout, self.stderr = io.BytesIO(), io.BytesIO(), io.BytesIO()
        self.state, self.late, self.refuses, self.broken, self.waits = None, late, refuses, broken, []

    def poll(self):
        return self.state

    def kill(self):
        if self.refuses:
            raise PermissionError("refused")
        self.state = -9 if self.late is None else self.late

    def wait(self, timeout=None):
        require(timeout is not None, "an unbounded wait")
        self.waits.append(timeout)
        if self.broken:
            raise OSError("the wait failed")
        if self.state is None:
            raise subprocess.TimeoutExpired("child", timeout)
        return self.state


def failure_of(action):
    try:
        action()
    except Exception as error:
        return error
    raise AssertionError("it did not fail")


def ownership_self_test():
    for late, refuses, broken, raised, recorded in (
            (None, False, False, AssertionError("the input was not asked for"), -9),
            (None, False, False, RuntimeError("change"), -9),
            (None, False, False, subprocess.TimeoutExpired("child", 1), -9),
            (None, True, False, AssertionError("no kill"), "unconfirmed"),
            (0, False, False, subprocess.TimeoutExpired("child", 1), 0),
            (None, True, False, None, "unconfirmed"),
            (None, False, True, RuntimeError("change"), "unconfirmed"),
            (None, False, True, None, "unconfirmed")):
        child, entry = Child(late, refuses, broken), {}

        def block():
            with owned(child, entry, 1):
                if raised:
                    raise raised

        error = failure_of(block)
        require(error is raised if raised else isinstance(error, AssertionError), f"the failure was replaced: {error!r}")
        equal(entry, {"exit": recorded}, "the record of the child")
        require(child.waits == [1] and all(p.closed for p in (child.stdin, child.stdout, child.stderr)),
                "the child was not reaped and closed")


class Offline(Case):
    """A case with no listener: its service and every process are doubles."""

    scans = 0

    def serve(self, leaf="good"):
        server = S3.__new__(S3)
        server.objects, server.failures, server.requests, server.override = {}, [], [], None
        server.exchanges, server.connections = [], 0
        server.lock, server.port = threading.Lock(), 1
        server.acceptor, server.threads, server.closes = SimpleNamespace(is_alive=lambda: False), [], 0

        def close():
            server.closes += 1

        server.close = close
        self.servers.append(server)
        return server

    def scan(self):
        self.scans += 1
        super().scan()


def spawned(code, out=b"", err=b""):
    return lambda *_, **__: SimpleNamespace(returncode=code, stdout=out, stderr=err)


def wrong_exit(c):
    c.spawn = spawned(1, b"canary-secret-1")
    c.s3("check")


def bad_utf8(c):
    c.spawn = spawned(0, b"\xff canary-secret-2")
    c.s3("check")


def split_mark(c):
    c.spawn = spawned(0, b"can", b"ary-secret-3")
    c.s3("check")


def record_mismatch(c):
    equal(["canary-secret-4"], ["other"], "record")


def service_fault(c):
    def raising(request):
        raise RuntimeError("canary-server-fault")

    c.server.script = raising
    c.server._answer(None, {"path": "/x"})


def halves(c):
    """One file that ends in the start of a mark and begins with its rest: joined
    to itself it would hold one."""
    (c.dir / "halves").write_bytes(b"ary- and no more: can")


def halves_failing(c):
    halves(c)
    raise AssertionError("the early failure")


class Unreadable(Offline):
    def scan(self):
        self.scans += 1
        raise AssertionError("the scan failed canary-scan")


def late_fault(c):
    c.server.close = lambda: c.server.failures.append("canary-late-fault")


def late_fault_after_failure(c):
    late_fault(c)
    raise AssertionError("the early failure")


def thread_left(c):
    c.server.acceptor = SimpleNamespace(is_alive=lambda: True)


def refused_close(c):
    second = c.serve()

    def close():
        c.server.closes += 1
        raise RuntimeError("canary-close")

    c.server.close = close
    c.second = second


def clean_close(c):
    c.second = c.serve()


def planted(c, path):
    """A mark across a chunk edge of a file of the case."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"x" * (CHUNK - 3) + b"canary-planted")


def unrelated_record(c):
    planted(c, c.dir / "unrelated.cred")


def unrelated_record_failing(c):
    unrelated_record(c)
    raise AssertionError("the early failure")


def wrong_account(c):
    planted(c, c.record_path("stranger"))


def wrong_account_failing(c):
    wrong_account(c)
    raise AssertionError("the early failure")


def home_record(c, account):
    return c.dir / "home" / ".noko" / "nokoapp" / "credentials" / "s3" / f"{account}.cred"


def wrong_home_account(account, failing):
    """A case with a mark in a record that only the store may hold, not HOME."""
    def case(c):
        planted(c, home_record(c, account))
        require(not failing, "the early failure")

    case.__name__ = f"wrong_home_{account}_{int(failing)}"
    return case


def genuine_records(c):
    for path in (*(c.record_path(account) for account in STORE_ACCOUNTS), home_record(c, "reports")):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(CREDENTIAL)


def scan_and_close_self_test(run, record):
    """One scan however a case ends, and one close of every server before the
    verdict, whose failures join the case's own."""
    made = []

    def judged(case, kind=Offline):
        def make(run, name):
            made.append(kind(run, name))
            return made[-1]

        case_name = f"{case.__name__}_{len(made)}"

        def renamed(c):
            case(c)

        renamed.__name__ = case_name
        with redirect_stdout(io.StringIO()):
            _, fault = report_case(run, record, "self", renamed, make=make)
        require(fault is None or "canary-" not in fault, "a diagnostic repeats a secret")
        return fault, made[-1]

    def passes(c):
        pass

    for case, kind, texts, absent in (
            (halves, Offline, [], None),
            (unrelated_record, Offline, [LEAKED], None),
            (unrelated_record_failing, Offline, ["the early failure", LEAKED], None),
            (wrong_account, Offline, [LEAKED], None),
            (wrong_account_failing, Offline, ["the early failure", LEAKED], None),
            (genuine_records, Offline, [], None),
            *((wrong_home_account(account, failing), Offline,
               ["the early failure", LEAKED] if failing else [LEAKED], None)
              for account in ("narrow", "wide", "small", "second") for failing in (False, True)),
            (halves_failing, Offline, ["the early failure"], LEAKED),
            (service_fault, Offline, ["the service saw a wrong request"], None),
            (passes, Unreadable, ["the scan failed [canary]"], None),
            (wrong_exit, Unreadable, [LEAKED, "the scan failed [canary]"], None),
            (late_fault, Offline, ["the service saw a wrong request: ['[canary]']"], None),
            (late_fault_after_failure, Offline, ["the early failure", "the service saw a wrong request"], None),
            (thread_left, Offline, ["a server thread did not end"], None),
            (refused_close, Offline, ["RuntimeError: [canary]"], None),
            (clean_close, Offline, [], None)):
        fault, context = judged(case, kind)
        equal(context.scans, 1, f"{case.__name__}: scans")
        require((fault is None) == (not texts), f"{case.__name__}: {fault}")
        require(all(text in fault for text in texts), f"{case.__name__}: {fault}")
        require(absent is None or absent not in fault, f"{case.__name__}: a second scan")
        if case in (refused_close, clean_close):
            equal((context.server.closes, context.second.closes), (1, 1), f"{case.__name__}: closes")


def reasons_self_test(run, record):
    """Only a case that failed by its labelled check alone carries the label:
    a close error, a leak, a late service fault or another check do not."""
    def labelled(c):
        with intended("planted", WrongExit, lambda e: e.got == 0):
            raise WrongExit(0, "the planted reason")

    def other_exit(c):
        with intended("planted", WrongExit, lambda e: e.got == 0):
            raise WrongExit(1, "another exit")

    def other_check(c):
        with intended("planted", WrongExit):
            require(False, "another check")

    def with_close(c):
        refused_close(c)
        labelled(c)

    def closes_badly(c):
        refused_close(c)

    def leaks(c):
        unrelated_record(c)
        labelled(c)

    def late(c):
        late_fault(c)
        labelled(c)

    for number, (case, expected) in enumerate(((labelled, ("planted",)), (other_exit, (None,)),
                                                (other_check, (None,)), (with_close, ("planted", None)),
                                                (closes_badly, (None,)), (leaks, ("planted", None)),
                                                (late, ("planted", None)))):
        def renamed(c, case=case):
            case(c)

        renamed.__name__ = f"reason_{number}"
        with redirect_stdout(io.StringIO()):
            _, report = report_case(run, record, "self", renamed, make=Offline)
        equal(report.causes, expected, f"reason control {case.__name__}")

    probe_self_test(run, record)
    evidence_self_test(run, record)


def step(sent=(), code=0, name="", out=b"", connects=True, err=None):
    """One answer of a scripted driver: the service takes the (request, action)s,
    a request being (method, path, body[, headers]), and the command ends with
    the code, stdout and either err or the error line of name."""
    if err is None:
        err = json.dumps({"error": {"code": name}}, separators=(",", ":")) + "\n" if name else ""
    return sent, code, out, err, connects


def staged_driver(c, *steps):
    """A driver that signs in as asked and answers each other command with its
    step, the last one again for every further command."""
    rest = list(steps)

    def spawn(argv, **_):
        args = json.loads(Path(argv[1]).read_text())["args"]
        if args[0] == "login":
            account = args[args.index("--account") + 1]
            line = json.dumps({"status": "ok", "account": account}) + "\n"
            return SimpleNamespace(returncode=0, stdout=line.encode(), stderr=b"")
        sent, code, out, err, connects = rest.pop(0) if len(rest) > 1 else rest[0]
        c.server.connections += int(connects)
        for (method, path, body, *headers), action in sent:
            request = {"method": method, "path": path, "body": body, "headers": headers[0] if headers else []}
            c.server.requests.append(request)
            c.server.exchanges.append((request, action_tag(action)))
        return SimpleNamespace(returncode=code, stdout=out, stderr=err.encode())

    return spawn


def service_self_test(run):
    """The real exchange of a large reply: its bytes leave on the wire and only
    the request and a short tag stay."""
    case = Offline(run, "service")
    server = case.server
    action = raw(200, bytes(MAX_OBJECT))
    server.script = lambda request: action
    wire = []
    conn = SimpleNamespace(sendall=lambda data: wire.append((len(data), data is action["raw"])), unwrap=lambda: None)
    request = {"method": "GET", "path": "/x", "body": b"", "headers": []}
    server._answer(conn, request)
    equal(wire, [(len(action["raw"]), True)], "the reply on the wire")
    equal(server.exchanges, [(request, action_tag(action))], "the history")
    require(server.exchanges[0][0] is request and len(server.exchanges[0][1]) < 80, "the reply is retained")
    equal(len({action_tag(a) for a in (action, {"close": True}, {"silent": True}, {**action, "cut": True},
                                       error(404, "NoSuchKey"), error(404, "NoSuchBucket"))}), 6, "tags differ")


def evidence_self_test(run, record):
    """The real ranges and cursor_binding cases: only the one request, its own
    reply and the output of the defect together are the label."""
    path = f"/{BUCKET}/reports/a"

    def get(value="bytes=1-2", answer=WRONG_RANGES[1]):
        return ("GET", path, b"", [("Range", value)]), answer

    def wrong_bytes(sent=(get(),), **values):
        return step(sent, **{"out": b"da", **values})

    valid = (step(out=b"at"), step(out=b"ta"), step(code=1, name="RANGE"))

    def page(*keys, cursor=None):
        rows = [{"key": key, "size": 0, "etag": etag_of(b"")} for key in keys]
        line = {"objects": rows, "commonPrefixes": [], "nextCursor": cursor}
        return (json.dumps(line, separators=(",", ":")) + "\n").encode()

    base = {"list-type": "2", "prefix": "reports/", "max-keys": "2", "continuation-token": "page +/= 1"}
    second = [row_xml("reports/p/2", 0, etag_of(b""))]

    def listed(fields=None, extra="", answer=None):
        fields = base if fields is None else fields
        query = "&".join(f"{name}={quote(value, safe='-._~')}" for name, value in fields.items()) + extra
        # What the service of the case itself would answer to the genuine query.
        answer = answer or raw(200, listing_xml("".join(second), (), 2, False, None))
        return ("GET", f"/{BUCKET}?{query}", b""), answer

    replay = (step(out=page("reports/p/1", cursor="c")), step(out=page("reports/p/2")))

    def followed(sent=None, **values):
        return step((listed(),) if sent is None else sent, **{"out": page("reports/p/2"), **values})

    ranged, unbound, none = ("wrong_range_accepted",), ("foreign_cursor_accepted",), (None,)
    restarted = {name: value for name, value in base.items() if name != "continuation-token"}
    rows = [
        (ranges, (*valid[:2], step(code=1, name="RANGE"), wrong_bytes()), None, ranged),
        (ranges, (*valid, wrong_bytes(())), None, none),
        (ranges, (*valid, wrong_bytes((get(), get()))), None, none),
        (ranges, (*valid, wrong_bytes((get("bytes=0-1"),))), None, none),
        (ranges, (*valid, wrong_bytes((get(answer=WRONG_RANGES[0]),))), None, none),
        (ranges, (*valid, wrong_bytes(out=b"")), None, none),
        (ranges, (*valid, wrong_bytes(err="trace\n")), None, none),
        (ranges, (*valid, wrong_bytes()), late_fault, (*ranged, None)),
        (cursor_binding, (*replay, followed()), None, unbound),
        (cursor_binding, (*replay, followed(())), None, none),
        (cursor_binding, (*replay, followed((listed(restarted),))), None, none),
        (cursor_binding, (*replay, followed((listed(extra="&max-keys=2"),))), None, none),
        (cursor_binding, (*replay, followed(out=page("reports/p/1"))), None, none),
        (cursor_binding, (*replay, followed(out=b"{\n")), None, none),
        (cursor_binding, (*replay, followed((listed(answer=error(500, "InternalError")),))), None, none),
        (cursor_binding, (*replay, followed()), late_fault, (*unbound, None)),
    ]
    for number, (probe, steps, fault, expected) in enumerate(rows):
        def renamed(c, probe=probe, steps=steps, fault=fault):
            if fault:
                fault(c)
            c.spawn = staged_driver(c, *steps)
            probe(c)

        renamed.__name__ = f"evidence_{number}"
        with redirect_stdout(io.StringIO()):
            _, report = report_case(run, record, "self", renamed, make=Offline)
        equal(report.causes, expected, f"evidence control {number} {probe.__name__}")


def probe_self_test(run, record):
    """The real scope and lost_answer cases: the request of the defect, what the
    service did with it and the classified answer together are the label."""
    get = (("GET", f"/{BUCKET}/outside/x", b""), error(404, "NoSuchKey"))
    put = (("PUT", f"/{BUCKET}/reports/a", b"new"), {"close": True})
    reached = ("outside_prefix_sent",)
    hidden = ("lost_write_reported_definite",)
    none = (None,)
    rows = [
        (scope, ([get], 1, "NOT_FOUND"), {}, None, reached),
        (scope, ([], 1, "INPUT"), {"connects": False}, None, none),
        (scope, ([], -9, ""), {"err": ""}, None, none),
        (scope, ([], 1, "NOT_FOUND"), {}, None, none),
        (scope, ([(("GET", f"/{BUCKET}/outside/y", b""), get[1])], 1, "NOT_FOUND"), {}, None, none),
        (scope, ([get, get], 1, "NOT_FOUND"), {}, None, none),
        (scope, ([(get[0], error(403, "AccessDenied"))], 1, "NOT_FOUND"), {}, None, none),
        (scope, ([get], 1, "BAD_RESPONSE"), {}, None, none),
        (scope, ([get], 1, "NOT_FOUND"), {"out": b"x"}, None, none),
        (scope, ([get], 1, ""), {"err": "trace\n"}, None, none),
        (scope, ([get], 1, "NOT_FOUND"), {}, unrelated_record, (*reached, None)),
        (scope, ([get], 1, "NOT_FOUND"), {}, late_fault, (*reached, None)),
        (scope, ([get], 1, "NOT_FOUND"), {}, refused_close, (*reached, None)),
        (lost_answer, ([put], 1, "BAD_RESPONSE"), {}, None, hidden),
        (lost_answer, ([put], 5, "TEMPORARY"), {}, None, hidden),
        (lost_answer, ([put], 5, "BAD_RESPONSE"), {}, None, none),
        (lost_answer, ([put], 1, "INPUT"), {}, None, none),
        (lost_answer, ([], 5, "TEMPORARY"), {}, None, none),
        (lost_answer, ([put, put], 5, "TEMPORARY"), {}, None, none),
        (lost_answer, ([(put[0], error(500, "InternalError"))], 5, "TEMPORARY"), {}, None, none),
        (lost_answer, ([(("PUT", f"/{BUCKET}/reports/a", b""), put[1])], 5, "TEMPORARY"), {}, None, none),
        (lost_answer, ([put], 5, "TEMPORARY"), {"out": b"x"}, None, none),
        (lost_answer, ([put], 5, "TEMPORARY"), {}, late_fault, (*hidden, None)),
    ]
    for number, (probe, answer, options, fault, expected) in enumerate(rows):
        def renamed(c, probe=probe, answer=answer, options=options, fault=fault):
            if fault:
                fault(c)
            c.spawn = staged_driver(c, step(*answer, **options))
            probe(c)

        renamed.__name__ = f"probe_{number}"
        with redirect_stdout(io.StringIO()):
            _, report = report_case(run, record, "self", renamed, make=Offline)
        equal(report.causes, expected, f"probe control {number} {probe.__name__}")


def pipes_self_test():
    """A setup that is refused, makes no progress or never fills ends in a finite
    failure with each end closed once, and the body, which would start the child,
    does not run."""
    def room(capacity):
        left = [capacity]

        def write(_, data):
            if len(data) > left[0]:
                raise BlockingIOError
            left[0] -= len(data)
            return len(data)

        return write

    def raising(error):
        def refuse(*_):
            raise error

        return refuse

    def attempt(write=None, blocking=lambda *_: None, make=lambda: (7, 8), bad_closes=(), early=False):
        closed, ran = [], []
        write = write or room(70000)

        def close(fd):
            closed.append(fd)
            if fd in bad_closes:
                raise OSError(f"close {fd}")

        try:
            with saturated(make, close, write, blocking) as (ends, filled):
                ran.append(filled)
                if early:
                    ends.close(ends.first)
        except BaseException as error:
            return error, closed, ran
        return None, closed, ran

    equal(attempt(), (None, [7, 8], [70000]), "a pipe that fills")
    equal(attempt(write=room(70000), early=True), (None, [7, 8], [70000]), "a reader closed early")
    refused = OSError("refused")
    for what, values in (("write", {"write": raising(refused)}), ("first mode", {"blocking": raising(refused)}),
                         ("second mode", {"blocking": lambda _, on: raising(refused)() if on else None,
                                          "write": room(3)})):
        equal(attempt(**values), (refused, [7, 8], []), what + " refused")
    equal(attempt(make=raising(refused)), (refused, [], []), "no pipe")
    for what, write, text in (("no progress", lambda *_: 0, "took nothing"),
                              ("endless", lambda _, data: len(data), "never filled")):
        error, closed, ran = attempt(write=write)
        require(isinstance(error, AssertionError) and text in str(error), f"{what}: {error!r}")
        equal((closed, ran), ([7, 8], []), what)
    calls = []
    attempt(write=lambda _, data: calls.append(1) or len(data))
    equal(len(calls), 4096, "the writes of an endless pipe")
    for bad in ((7,), (8,), (7, 8)):
        error, closed, _ = attempt(bad_closes=bad)
        require(isinstance(error, OSError) and str(error) == f"close {bad[0]}", f"close {bad}: {error!r}")
        equal(closed, [7, 8], f"close {bad}")
        error, closed, _ = attempt(write=raising(refused), bad_closes=bad)
        require(error is refused, f"close {bad} replaced the write error: {error!r}")
        equal(closed, [7, 8], f"close {bad} after a refused write")


def diagnostics_self_test():
    """Canaries in a wrong exit, bad UTF-8, a split mark, a record mismatch and a
    service fault: each case fails by name through the runner's own report and no
    report repeats one. Scanning costs the bytes scanned."""
    with tempfile.TemporaryDirectory() as folder:
        folder = Path(folder)
        record = job_record.Record("s3-self")
        run = SimpleNamespace(driver="driver", dir=folder, record=record, pki=SimpleNamespace(ca_pem="ca"))
        made = []

        def make(run, name):
            made.append(Offline(run, name))
            return made[-1]

        expected = {wrong_exit: LEAKED, bad_utf8: LEAKED, split_mark: LEAKED,
                    record_mismatch: "record: got", service_fault: "the service saw a wrong request"}
        said = io.StringIO()
        with redirect_stdout(said):
            failed = dict(report_case(run, record, "self", case, make=make) for case in expected)
            show(failed)
        equal(list(failed), [case.__name__ for case in expected], "one report a case")
        for case, text in expected.items():
            require(failed[case.__name__] is not None and text in failed[case.__name__],
                    f"{case.__name__} did not fail as intended")
        require(all(c.scans for c in made), "the files of a failed case are scanned")
        evidence = json.dumps([record.jobs, record.commands])
        report = mismatch("seeded", {"wrong_exit": "planted"}, failed)
        for text in (*failed.values(), said.getvalue(), evidence, report):
            require("canary-" not in text, "a diagnostic repeats a secret")

        service_self_test(run)
        scan_and_close_self_test(run, record)
        reasons_self_test(run, record)

        # A mark across the edge of two chunks, two streams and two files is found.
        edge = folder / "edge"
        edge.write_bytes(b"x" * (CHUNK - 3) + b"canary-")
        failure_of(lambda: Marks().file(edge))
        split = Marks()
        split.feed(b"....can")
        failure_of(lambda: split.feed(b"ary-"))
        first, second = folder / "first", folder / "second"
        first.write_bytes(b"....can")
        second.write_bytes(b"ary-....")
        across = Marks()
        across.file(first)
        failure_of(lambda: across.file(second))

        # The largest result through a case, beside one or fourteen configs: the
        # scan adds their bytes only, and holds no more than what a mark straddles.
        largest = bytes(MAX_OBJECT)
        for count in (1, 14):
            case = Offline(run, f"cost-{count}")
            for number in range(count):
                (case.dir / f"config-{number}.json").write_bytes(b"{}")
            key = case.dir / "key.json"
            key.write_bytes(CREDENTIAL)
            case.exempt.add(key)
            case.record_path().parent.mkdir(parents=True)
            case.record_path().write_bytes(CREDENTIAL)
            case.marks = Marks()
            case.clean(largest)
            equal(case.marks.examined, MAX_OBJECT, "the result is examined once")
            case.scan()
            equal(case.marks.examined - MAX_OBJECT, 2 * count, "the files add their own bytes")
            equal(len(case.marks.tail), len(MARK) - 1, "what is held between streams")


def parse(argv):
    return case_selection.command(argv, CASES, case_selection.MODES)


def main():
    if sys.argv[1:2] == ["source"]:
        source_rules()
        return
    case_selection.self_test()
    mutation_reasons.self_test()
    case_selection.runner_control(parse, "pages", "ranges")
    ownership_self_test()
    pipes_self_test()
    diagnostics_self_test()
    try:
        driver, noko, directory, names, chosen = parse(sys.argv[1:])
    except case_selection.Refused as refusal:
        sys.exit(f"selection refused: {refusal}")
    failed = run_cases(driver, noko, directory, names)
    show(failed)
    sys.exit(case_selection.verdict(chosen, failed))


if __name__ == "__main__":
    main()
