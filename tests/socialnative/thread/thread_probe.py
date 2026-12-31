"""Run the external Threads consumer against a synthetic TLS provider."""

from http.server import BaseHTTPRequestHandler, HTTPServer
import argparse
import json
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
from threading import Thread


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def log_message(self, *_):
        pass

    def serve_reply(self, method):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.seen.append((method, self.path, self.headers.get("Authorization"), body))
        if self.path in ("/v1.0/200?fields=id%2Cstatus", "/v1.0/200?fields=id%2Cstatus%2Cowner"):
            status = "PUBLISHED" if self.server.published else "FINISHED"
            reply = {"id": "200", "status": status}
            if self.path.endswith("%2Cowner"):
                reply["owner"] = {"id": "100"}
        elif self.path == "/v1.0/100/threads_publish" and method == "POST":
            self.server.published = True
            if self.server.drop:
                self.connection.shutdown(socket.SHUT_RDWR)
                self.close_connection = True
                return
            reply = {"id": "300"}
        elif self.path == "/v1.0/100?fields=id":
            reply = {"id": "100"}
        elif self.path == "/v1.0/100/threads" and method == "POST":
            reply = {"id": "200"}
        elif self.path == "/v1.0/me?fields=id%2Cusername":
            reply = {"id": "100", "username": "fixture", "access_token": "fixture-reader", "name": "omit"}
        elif self.path == "/v1.0/100/threads?fields=id&after=repeat":
            reply = {"data": [{"id": "200"}], "paging": {"cursors": {"after": "repeat"}}}
        elif self.path.startswith("/v1.0/40") and method == "GET":
            identifier = self.path.split("?")[0].rsplit("/", 1)[1]
            reply = {"id": identifier, "owner": "100", "is_reply": True,
                     "hide_status": "HIDDEN" if identifier == "403" else "NOT_HIDDEN",
                     "reply_approval_status": "PENDING"}
        elif self.path == "/v1.0/400/repost" and method == "POST":
            reply = {"id": "600"}
        elif self.path == "/v1.0/401" and method == "DELETE":
            reply = {"success": True}
        elif self.path in ("/v1.0/402/manage_reply", "/v1.0/403/manage_reply",
                           "/v1.0/404/manage_pending_reply", "/v1.0/405/manage_pending_reply") and method == "POST":
            reply = {"success": True}
        else:
            self.send_error(404)
            return
        payload = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        self.serve_reply("GET")

    def do_POST(self):
        self.serve_reply("POST")

    def do_DELETE(self):
        self.serve_reply("DELETE")


def exercise(driver, root, ca, peer):
    def invoke(directory, mode, *argv):
        child = subprocess.run(
            [driver, directory, ca, str(peer.server_port), mode, *argv],
            check=True, text=True, capture_output=True, timeout=20,
        )
        for secret in ("fixture-reader", "fixture-writer"):
            assert secret not in child.stdout and secret not in child.stderr, child.returncode
        return child.stdout.strip()

    def reset(case):
        path = root / case
        path.mkdir(mode=0o700)
        invoke(path, "seed", "-")
        peer.seen.clear()
        peer.published = False
        peer.drop = False
        return path

    def issue(directory, args, case="normal"):
        category, payload = invoke(directory, case, *args, "--plan").split("\n", 1)
        assert category == "Complete", payload
        preview = json.loads(payload)
        assert preview["operation"] == args[0]
        assert preview["expires"] - preview["issued"] == 300
        return preview

    def apply(directory, args, approval, confirm, case="normal"):
        result = invoke(directory, case, *args, "--apply", approval["intent"],
                        "--confirm", approval["confirm"], "--confirm-id", confirm)
        return result.split("\n", 1)

    def requests(expected):
        actual = peer.seen[:]
        peer.seen.clear()
        assert actual == expected, actual

    read = ("me", "--account", "reader", "--grant", "me", "--fields", "id,username")
    create = ("create", "--account", "writer", "--grant", "create", "--reader-account", "reader",
              "--reader-grant", "me", "--user-id", "100", "--media-type", "TEXT", "--text", "a + b")
    publish = ("publish", "--account", "writer", "--grant", "publish", "--reader-account", "reader",
               "--reader-grant", "container-status", "--user-id", "100", "--creation-id", "200")
    check_container = ("GET", "/v1.0/200?fields=id%2Cstatus%2Cowner", "Bearer fixture-reader", b"")
    submit = ("POST", "/v1.0/100/threads_publish", "Bearer fixture-writer", b"creation_id=200")

    path = reset("create-and-publish")
    category, data = invoke(path, "normal", *read).split("\n", 1)
    assert category == "Complete" and json.loads(data) == {"id": "100", "username": "fixture"}, data
    requests([("GET", "/v1.0/me?fields=id%2Cusername", "Bearer fixture-reader", b"")])
    assert invoke(path, "normal", *read, "--fields", "id") == "Invalid"
    requests([])
    repeat = invoke(path, "normal", "posts", "--account", "reader", "--grant", "posts",
                    "--user-id", "100", "--after", "repeat", "--fields", "id")
    assert repeat == "Partial", repeat
    requests([("GET", "/v1.0/100/threads?fields=id&after=repeat", "Bearer fixture-reader", b"")])
    prepared = issue(path, create)
    requests([])
    category, receipt = apply(path, create, prepared, "100")
    assert category == "Complete" and json.loads(receipt)["container_id"] == "200", receipt
    requests([("GET", "/v1.0/100?fields=id", "Bearer fixture-reader", b""),
              ("POST", "/v1.0/100/threads", "Bearer fixture-writer", b"media_type=TEXT&text=a+%2B+b")])
    prepared = issue(path, publish)
    requests([])
    category, receipt = apply(path, publish, prepared, "200")
    assert category == "Complete" and json.loads(receipt)["durable"]
    requests([check_container, submit])
    category, status = invoke(path, "normal", *publish, "--status", prepared["intent"]).split("\n", 1)
    assert category == "Complete" and json.loads(status)["durable"]
    requests([])

    path = reset("moderation")
    for name, key, target, method, route, body in (
        ("repost", "media-id", "400", "POST", "/repost", b""),
        ("delete", "media-id", "401", "DELETE", "", b""),
        ("hide-reply", "reply-id", "402", "POST", "/manage_reply", b"hide=true"),
        ("unhide-reply", "reply-id", "403", "POST", "/manage_reply", b"hide=false"),
        ("approve-reply", "reply-id", "404", "POST", "/manage_pending_reply", b"approve=true"),
        ("ignore-reply", "reply-id", "405", "POST", "/manage_pending_reply", b"approve=false"),
    ):
        args = (name, "--account", "writer", "--grant", name, "--reader-account", "reader",
                "--reader-grant", "post", f"--{key}", target)
        prepared = issue(path, args)
        requests([])
        category, receipt = apply(path, args, prepared, target)
        assert category == "Complete" and json.loads(receipt)["durable"], receipt
        requests([("GET", f"/v1.0/{target}?fields=id%2Cowner%2Cis_reply%2Chide_status%2Creply_approval_status",
                   "Bearer fixture-reader", b""),
                  (method, f"/v1.0/{target}{route}", "Bearer fixture-writer", body)])

    path = reset("lost-acknowledgement")
    prepared = issue(path, publish)
    competing = issue(path, publish)
    peer.drop = True
    category, _ = apply(path, publish, prepared, "200")
    assert category == "Unknown"
    requests([check_container, submit])
    # A later provider snapshot may still show FINISHED. The durable action
    # claim, independently of this check, must suppress the second POST.
    peer.published = False
    category, _ = apply(path, publish, competing, "200")
    assert category == "Unknown"
    requests([check_container])
    peer.published = True
    category, status = invoke(path, "normal", *publish, "--status", prepared["intent"]).split("\n", 1)
    assert category == "Complete" and json.loads(status)["durable"]
    requests([check_container])

    path = reset("saved-approval")
    prepared = issue(path, publish, "saved")
    approval = ("--apply", prepared["intent"], "--confirm", prepared["confirm"], "--confirm-id", "200")
    fresh = invoke(path, "fresh", *publish, *approval)
    assert fresh != "Denied"
    requests([])
    category, receipt = apply(path, publish, prepared, "200", "saved")
    assert category == "Complete" and json.loads(receipt)["durable"]
    requests([check_container, submit])
    assert invoke(path, "resume", *publish, *approval) == fresh
    assert invoke(path, "fresh", *publish, *approval) == "Denied"
    requests([])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="thread-peer-", dir=args.work_root) as name:
        root = Path(name)
        ca, key = root / "fixture.pem", root / "fixture.key"
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-nodes", "-days", "1", "-subj", "/CN=threads-fixture",
            "-addext", "subjectAltName=DNS:graph.threads.com", "-keyout", key, "-out", ca,
        ], check=True, capture_output=True, timeout=20)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(ca, key)
        with HTTPServer(("127.0.0.1", 0), Peer) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            server.seen = []
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                exercise(args.driver.resolve(), root, ca, server)
            finally:
                server.shutdown()
                worker.join()


if __name__ == "__main__":
    main()
