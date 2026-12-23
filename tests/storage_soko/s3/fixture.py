"""One-run loopback fixture for the Soko S3 client exercise. Test-only.

Usage: python3 -I -B fixture.py <exercise-binary>

Binds only the literal 127.0.0.1 with an OS-assigned port, runs the exercise
binary once against it, joins the server thread and closes the socket. It never
signs. Authorization is checked against the pinned Soko oracle
(vendor/soko/tests/signing/check.py), loaded read-only by path. Credentials,
token, time, bucket and keys are fixed synthetic values.
"""
from hashlib import sha256
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
from threading import Thread

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ORACLE = ROOT / "vendor/soko/tests/signing/check.py"

HOST = "127.0.0.1"
REGION = "us-east-1"
TOKEN = "opaque/+=="
DATE = "20260101T000000Z"
BUCKET = "/example-bucket"
KEY_BIN = BUCKET + "/dir/a%20b%2B%E6%9D%B1"
PAYLOAD = b"\x00\xffa"
CURSOR = "tok+/=&"
BASE_SIGNED = ["host", "x-amz-content-sha256", "x-amz-date", "x-amz-security-token"]
PUT_SIGNED = sorted(BASE_SIGNED + ["content-type"])
EMPTY = b""

# Exact expected captures in order: method, encoded path, raw query, body,
# sorted signed header names.
EXPECTED = [
    ("PUT", KEY_BIN, "", PAYLOAD, PUT_SIGNED),
    ("HEAD", KEY_BIN, "", EMPTY, BASE_SIGNED),
    ("GET", KEY_BIN, "", EMPTY, BASE_SIGNED),
    ("GET", BUCKET, "list-type=2&prefix=dir%2F&max-keys=2", EMPTY, BASE_SIGNED),
    ("GET", BUCKET, "list-type=2&prefix=dir%2F&continuation-token=tok%2B%2F%3D%26&max-keys=2", EMPTY, BASE_SIGNED),
    ("DELETE", KEY_BIN, "", EMPTY, BASE_SIGNED),
    ("GET", BUCKET + "/dir/missing", "", EMPTY, BASE_SIGNED),
    ("GET", BUCKET, "list-type=2&prefix=bad%2F&max-keys=2", EMPTY, BASE_SIGNED),
    ("GET", BUCKET + "/dir/short", "", EMPTY, BASE_SIGNED),
    ("GET", BUCKET + "/dir/moved", "", EMPTY, BASE_SIGNED),
]

LISTING = ('<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
           "<Name>example-bucket</Name><Prefix>dir/</Prefix><KeyCount>{n}</KeyCount>"
           "<MaxKeys>2</MaxKeys><IsTruncated>{more}</IsTruncated>{token}{rows}</ListBucketResult>")
ROW = ("<Contents><Key>{key}</Key><Size>{size}</Size>"
       '<LastModified>2026-01-01T00:00:00Z</LastModified><ETag>"x"</ETag></Contents>')
LAST_MODIFIED = "Thu, 01 Jan 2026 00:00:00 GMT"


def load_oracle():
    spec = importlib.util.spec_from_file_location("soko_signing_check", ORACLE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.authorization


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def setup(self):
        super().setup()
        self.connection.settimeout(5)

    def reply(self, status, data=b"", length=None, **headers):
        self.send_response(status)
        if status != 204:
            self.send_header("Content-Length", str(len(data) if length is None else length))
        self.send_header("Connection", "close")
        for key, value in headers.items():
            self.send_header(key.replace("_", "-"), value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)
        self.wfile.flush()
        self.close_connection = True

    def signed_names_ok(self, body):
        """Check the signed shape; Soko's signature is checked by the oracle."""
        auth = self.headers.get("Authorization", "")
        marker = "SignedHeaders="
        if marker not in auth:
            return None
        names = auth.split(marker, 1)[1].split(",", 1)[0].split(";")
        if any(len(self.headers.get_all(name, [])) != 1 for name in names):
            return None
        signed = {name: " ".join(self.headers[name].split()) for name in names}
        digest = sha256(body).hexdigest()
        checks = (signed.get("host") == f"{HOST}:{self.server.server_port}"
                  and signed.get("x-amz-date") == DATE
                  and signed.get("x-amz-security-token") == TOKEN
                  and signed.get("x-amz-content-sha256") == digest)
        if not checks:
            return None
        expected = self.server.authorization(self.command, self.path, REGION, signed, digest)
        if not hmac.compare_digest(expected, auth):
            return None
        return sorted(names)

    def handle_any(self):
        count = self.headers.get("Content-Length", "0")
        if not count.isdecimal() or int(count) > 4096:
            return self.reply(413)
        body = self.rfile.read(int(count))
        path, _, query = self.path.partition("?")
        names = self.signed_names_ok(body)
        self.server.captures.append((self.command, path, query, body, names,
                                     self.headers.get("Content-Type")))
        step = len(self.server.captures)
        if names is None:
            return self.reply(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        port = self.server.server_port
        if step == 1:
            return self.reply(200, ETag='"put-tag"')
        if step == 2:
            return self.reply(200, length=len(PAYLOAD), ETag='"put-tag"',
                              Content_Type="application/octet-stream", Last_Modified=LAST_MODIFIED)
        if step == 3:
            return self.reply(200, PAYLOAD, ETag='"put-tag"',
                              Content_Type="application/octet-stream", Last_Modified=LAST_MODIFIED)
        if step == 4:
            rows = ROW.format(key="dir/a", size=1) + ROW.format(key="dir/a b+東", size=3)
            token = "<NextContinuationToken>tok+/=&amp;</NextContinuationToken>"
            return self.reply(200, LISTING.format(n=2, more="true", token=token, rows=rows).encode(),
                              Content_Type="application/xml")
        if step == 5:
            rows = ROW.format(key="dir/z", size=0)
            return self.reply(200, LISTING.format(n=1, more="false", token="", rows=rows).encode(),
                              Content_Type="application/xml")
        if step == 6:
            return self.reply(204)
        if step == 7:
            return self.reply(404, b"<Error><Code>NoSuchKey</Code><Message>m</Message></Error>")
        if step == 8:
            return self.reply(200, b"<ListBucketResult><KeyCount>", Content_Type="application/xml")
        if step == 9:
            # Promise ten bytes, send three and close.
            self.send_response(200)
            self.send_header("Content-Length", "10")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"abc")
            self.wfile.flush()
            self.close_connection = True
            return None
        if step == 10:
            return self.reply(307, Location=f"http://{HOST}:{port}{BUCKET}/redirect-target")
        return self.reply(500)

    do_PUT = do_HEAD = do_GET = do_DELETE = handle_any


def verify(captures):
    problems = []
    if len(captures) != len(EXPECTED):
        problems.append(f"request count {len(captures)}, expected {len(EXPECTED)}")
    for index, (got, want) in enumerate(zip(captures, EXPECTED), 1):
        method, path, query, body, names, content_type = got
        if (method, path, query, body) != want[:4]:
            problems.append(f"request {index}: got {(method, path, query, body)!r}, expected {want[:4]!r}")
        if names != want[4]:
            problems.append(f"request {index}: signed headers or signature rejected, got {names!r}")
        if method == "PUT" and content_type != "application/octet-stream":
            problems.append(f"request {index}: content type {content_type!r}")
    if any("redirect-target" in capture[1] for capture in captures):
        problems.append("redirect target was requested")
    return problems


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: fixture.py <exercise-binary>")
    binary = str(Path(sys.argv[1]).resolve())
    authorization = load_oracle()
    scratch = os.environ.get("TMPDIR", "")
    if not scratch or not os.path.isdir(scratch):
        sys.exit("TMPDIR must name the private run directory")
    # No proxy or credential variables reach the exercise.
    env = {"HOME": scratch, "TMPDIR": scratch, "TMP": scratch, "TEMP": scratch}
    server = HTTPServer((HOST, 0), Handler)
    server.authorization = authorization
    server.captures = []
    worker = Thread(target=server.serve_forever, args=(0.05,))
    worker.start()
    try:
        done = subprocess.run([binary, str(server.server_port)], env=env, cwd=scratch,
                              timeout=60, capture_output=True, text=True)
    finally:
        server.shutdown()
        worker.join()
        server.server_close()
    problems = verify(server.captures)
    if done.returncode != 0:
        problems.append(f"exercise exit {done.returncode}: {done.stderr.strip()}")
    if "s3 exercise ok" not in done.stdout:
        problems.append("missing success line")
    if problems:
        for problem in problems:
            print("FAIL:", problem, file=sys.stderr)
        sys.exit(1)
    print(f"{len(server.captures)} signed S3 loopback requests matched")


if __name__ == "__main__":
    main()
