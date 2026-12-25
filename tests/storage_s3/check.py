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
import datetime
import gzip
import hashlib
import hmac
import json
import os
from pathlib import Path
import pty
import re
import socket
import ssl
import subprocess
import sys
import threading
import time
import traceback
from urllib.parse import parse_qsl, quote, unquote
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
sys.path.append(str(ROOT / "tests"))
import case_selection  # noqa: E402
import job_record  # noqa: E402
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


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r:.400}, want {want!r:.400}")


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


class S3(Server):
    """One bucket in a dictionary. override(request) may answer instead."""

    def __init__(self, cert, key):
        self.objects = {}
        self.failures = []
        self.override = None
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
        self.output = bytearray()
        self.exempt = set()
        self.servers = []
        self.server = self.serve()

    def serve(self, leaf="good"):
        server = S3(*self.run.pki.leaves[leaf])
        self.servers.append(server)
        return server

    def close(self):
        for server in self.servers:
            server.close()

    def environment(self, home=None):
        return {"HOME": str(home or self.dir), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin"}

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
            result = subprocess.run(argv, input=stdin, cwd=self.dir, env=self.environment(),
                                    capture_output=True, timeout=PROCESS_LIMIT)
            entry["exit"] = result.returncode
        self.output += result.stdout + result.stderr
        require(result.returncode == code, f"{args[:1]}: exit {result.returncode}, want {code}: "
                + (result.stdout + result.stderr)[-800:].decode(errors="replace"))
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
        everything = bytes(self.output)
        for path in self.dir.rglob("*"):
            if path.is_file() and path.suffix != ".cred" and path not in self.exempt:
                everything += path.read_bytes()
        require(b"canary-" not in everything, "a secret or the service's text reached output or a file")


def error_of(err):
    lines = err.splitlines()
    require(len(lines) == 1 and lines[0].startswith('{"error"'), "one error line: " + err[-400:])
    return json.loads(lines[0])["error"]


# Cases.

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


def ranges(c):
    c.login()
    c.server.put("reports/a", b"data")
    equal(c.get("reports/a", "--range", "1-2"), b"at", "a range")
    equal(c.get("reports/a", "--range", "2-99"), b"ta", "a range past the end")
    wrong = [raw(200, b"data"),
             raw(206, b"da", ["Content-Range: bytes 0-1/4"]),
             raw(206, b"at", ["Content-Range: bytes 1-2/2"])]
    for answer in wrong:
        c.server.override = lambda request, answer=answer: answer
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
            try:
                deadline = time.monotonic() + PROCESS_LIMIT
                while not mark.exists():
                    require(time.monotonic() < deadline and process.poll() is None, "the input was not asked for")
                    time.sleep(0.01)
                change()
                out, err = process.communicate(b"data", timeout=PROCESS_LIMIT)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
            entry["exit"] = process.returncode
        c.output += out + err
        if change is unchanged:
            equal((process.returncode, err), (0, b""), "an unchanged account")
            equal(c.server.objects["reports/a"]["body"], b"data", "stored")
            continue
        equal((process.returncode, out), (5, b""), change.__name__)
        equal(error_of(err.decode())["code"], "TEMPORARY", change.__name__)
        equal((c.server.connections - before, second.connections, c.server.objects), (0, 0, {}),
              change.__name__ + ": no request and no change")


def cursor_binding(c):
    c.login()
    c.login("wide", prefix="")
    for key in ("reports/p/1", "reports/p/2"):
        c.server.put(key, b"")
    cursor = c.ok("list", "--account", "reports", "--limit", "1")["nextCursor"]
    equal(c.ok("list", "--account", "reports", "--limit", "1", "--cursor", cursor)["objects"][0]["key"],
          "reports/p/2", "the same listing")
    before = c.server.connections
    for args in (["--account", "reports", "--limit", "2"],
                 ["--account", "reports", "--limit", "1", "--prefix", "reports/p"],
                 ["--account", "reports", "--limit", "1", "--delimiter", "/"],
                 ["--account", "wide", "--limit", "1", "--prefix", "reports/"]):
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
            before = len(c.server.requests)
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
        c.output += result.stdout + result.stderr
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
    main_end, terminal = pty.openpty()
    try:
        equal(error_of(noko(*login, code=3, stdin=terminal)[1])["code"], "CONFIG", "typed input")
    finally:
        os.close(main_end)
        os.close(terminal)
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


CASES = [round_trip, odd_keys, pages, ranges, conditions, scope, destination_drift, cursor_binding, service_errors, lost_answer,
         reads_repeat, limits, redirect, bad_pages, stored_gzip, accounts, certificate, shipped]
EXCLUSIVE = (destination_drift,)


def run_cases(driver, noko, directory, names=None, record=None, label="clean"):
    """Runs the cases with at most two commands at once; returns {name: error} of
    the failed ones."""
    chosen = case_selection.select(CASES, names)
    if record is None:
        with job_record.recording("s3-cases", Path(directory) / "jobs.json") as record:
            return run_cases(driver, noko, directory, names, record, label)
    run = Run(driver, noko, directory, record)

    def one(case, slots=1):
        start = time.monotonic()
        context = None
        with record.job(f"{run.dir.name}/{case.__name__}", label, slots=slots) as entry:
            try:
                context = Case(run, case.__name__)
                case(context)
                context.scan()
                faults = [fault for server in context.servers for fault in server.failures]
                require(not faults, f"the service saw a wrong request: {faults}")
                fault = None
            except Exception as error:
                entry["failure"] = job_record.category(error)
                fault = traceback.format_exc()
            finally:
                if context:
                    context.close()
        print(f"{'ok  ' if fault is None else 'FAIL'} {case.__name__} {time.monotonic() - start:.1f}s", flush=True)
        return case.__name__, fault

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


def parse(argv):
    return case_selection.command(argv, CASES, case_selection.MODES)


def main():
    if sys.argv[1:2] == ["source"]:
        source_rules()
        return
    case_selection.self_test()
    case_selection.runner_control(parse, "pages", "ranges")
    try:
        driver, noko, directory, names, chosen = parse(sys.argv[1:])
    except case_selection.Refused as refusal:
        sys.exit(f"selection refused: {refusal}")
    failed = run_cases(driver, noko, directory, names)
    for name, fault in failed.items():
        print(f"--- {name}\n{fault}")
    sys.exit(case_selection.verdict(chosen, failed))


if __name__ == "__main__":
    main()
