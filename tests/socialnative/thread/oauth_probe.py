"""Check the native Threads exchange with synthetic private input and pinned loopback TLS."""
import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import ssl
import sys
from tempfile import TemporaryDirectory
from threading import Thread
from urllib.parse import parse_qs

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "x"))
from probe import isolated_run


HOST = "graph.threads.com"
REDIRECT = "https://example.test/callback"
HIDDEN = (b"fixture-code", b"fixture-client-secret", b"fixture-writer", b"fixture-exchanged")


class ExchangePeer(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        length = int(self.headers["Content-Length"])
        assert 0 < length <= 4096
        form = parse_qs(self.rfile.read(length).decode(), strict_parsing=True)
        self.server.requests.append((
            self.command, self.headers["Host"], self.path, self.headers["Content-Type"],
            self.headers.get("Authorization"), form,
        ))
        body = json.dumps({"access_token": "fixture-exchanged", "user_id": "100", "expires_in": 1000}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def exercise(driver, root, cert, peer):
    def invoke(home, mode, *argv, expected):
        result = isolated_run(driver, (home, cert, peer.server_port, mode, *argv), home, peer.server_port)
        assert result.returncode == 0 and not result.stderr, (mode, result.returncode)
        assert all(secret not in result.stdout + result.stderr for secret in HIDDEN)
        assert result.stdout == expected, (mode, result.stdout)

    def fixture(name):
        home = root / name
        home.mkdir(mode=0o700)
        invoke(home, "seed-oauth", "-", expected=b"")
        return home

    prefix = ("oauth-exchange", "--account", "writer")
    grant = ("--grant", "oauth-exchange")
    client = ("--client-id", "fixture-app")
    redirect = ("--redirect-uri", REDIRECT)
    good = (*prefix, *grant, *client, *redirect)
    rejected = fixture("denied")
    for mode, argv, result in (
        ("oauth-42", good, b"Invalid\n"),
        ("oauth-129", good, b"Invalid\n"),
        ("oauth-43", (*prefix, *grant, *client, "--redirect-uri", REDIRECT + "/other"), b"Invalid\n"),
        ("oauth-43", (*prefix, *grant, "--client-id", "other-app", *redirect), b"Denied\n"),
        ("oauth-43", (*prefix, *client, *redirect), b"Invalid\n"),
        ("oauth-43", (*prefix, "--grant", "token-refresh", *client, *redirect), b"Invalid\n"),
        *(("oauth-43", (*good, flag, "synthetic-flag"), b"Invalid\n")
          for flag in ("--code", "--code-verifier", "--client-secret", "--app-account")),
    ):
        invoke(rejected, mode, *argv, expected=result)
        assert not peer.requests, "a refused exchange contacted the provider"

    for size in (43, 128):
        invoke(fixture(f"accepted-{size}"), f"oauth-{size}", *good, expected=b"Complete\n")
        assert peer.requests == [
            ("POST", HOST, "/oauth/access_token", "application/x-www-form-urlencoded", None,
             {"client_id": ["fixture-app"], "redirect_uri": [REDIRECT], "code": ["fixture-code"],
              "code_verifier": ["a" * size], "client_secret": ["fixture-client-secret"],
              "grant_type": ["authorization_code"]}),
        ]
        peer.requests.clear()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("driver", type=lambda path: Path(path).resolve(strict=True))
    parser.add_argument("--work-root", required=True, type=Path)
    parser.add_argument("--openssl", default="/usr/bin/openssl", type=Path)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="thread-oauth-", dir=args.work_root) as work:
        root = Path(work).resolve()
        cert, key = root / "ca.pem", root / "key.pem"
        generated = isolated_run(
            args.openssl, ("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={HOST}",
                           "-addext", f"subjectAltName=DNS:{HOST}", "-days", "1", "-out", cert, "-keyout", key),
            root, None,
        )
        assert generated.returncode == 0, "fixture TLS certificate generation failed"
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        with HTTPServer(("127.0.0.1", 0), ExchangePeer) as peer:
            peer.socket = tls.wrap_socket(peer.socket, server_side=True)
            peer.requests = []
            worker = Thread(target=peer.serve_forever)
            worker.start()
            try:
                exercise(args.driver, root, cert, peer)
            finally:
                peer.shutdown()
                worker.join()


if __name__ == "__main__":
    main()
