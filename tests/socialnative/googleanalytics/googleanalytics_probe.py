#!/usr/bin/env python3
"""Exercise the Google Analytics native family with a scoped synthetic TLS peer."""

import argparse
from collections import deque
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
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

    def do_GET(self):
        self.handle_request()

    def do_POST(self):
        self.handle_request()

    def do_DELETE(self):
        self.handle_request()

    def handle_request(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        host = self.headers.get("Host")
        credentials = self.headers.get("Authorization")
        self.server.requests.append((self.command, host, self.path, body, credentials))
        fixture = self.server.replies.popleft() if self.server.replies else (500, {})
        status, reply = fixture[:2]
        extra_headers = fixture[2] if len(fixture) == 3 else {}
        if isinstance(reply, bytes):
            raw = reply
        else:
            raw = json.dumps(reply, separators=(",", ":")).encode() if reply is not None else b""
        self.send_response(status)
        if status == 204:
            # HTTP/1.1 forbids response framing headers on a 204, even for length zero.
            assert not raw
        else:
            self.send_header("Content-Length", str(len(raw)))
            if reply is not None:
                self.send_header("Content-Type", "application/json")
        for name, value in extra_headers.items():
            self.send_header(name, value)
        self.end_headers()
        if raw:
            self.wfile.write(raw)

    def log_message(self, *_args):
        pass


ADMIN = "analyticsadmin.googleapis.com"
DATA = "analyticsdata.googleapis.com"
TAG_MANAGER = "tagmanager.googleapis.com"
WORKSPACE = "accounts/123/containers/456/workspaces/789"
PROPERTY = "properties/123"


def exercise(driver, ca, root, server):
    def private(name):
        directory = root / name
        directory.mkdir(mode=0o700)
        return directory

    def invoke(directory, operation, *opts, account="ar", cut="none", granted=True):
        rights = ["--grant", operation] if granted else []
        result = subprocess.run(
            [str(driver), str(directory.resolve()), str(ca), str(server.server_port),
             cut, operation, "--account", account, *rights, *opts],
            capture_output=True, check=True, text=True, timeout=20,
        )
        status, _, output = result.stdout.partition("\n")
        return status, json.loads(output) if output else None

    def requests(*wanted):
        obtained = server.requests[:]
        server.requests.clear()
        assert all(req[-1] == "Bearer synthetic-token" for req in obtained), "incorrect authorization"
        actual = [req[:-1] for req in obtained]
        assert actual == list(wanted), actual
        assert not server.replies

    def approve(directory, operation, operands, account, cut="none"):
        status, record = invoke(directory, operation, *operands, "--plan", account=account, cut=cut)
        assert status == "0 Complete", (status, record)
        assert record["operation"] == operation and record["phases"] == ["request"]
        assert record["expires"] - record["issued"] == 300
        requests()
        return record["intent"], record["confirm"]

    account_store = private("account")
    server.replies.append((200, {"name": "accounts/1", "displayName": "fixture"}))
    result = invoke(account_store, "ga_account", "--name", "accounts/1", "--select", "displayName")
    assert result == ("0 Complete", {"displayName": "fixture"}), result
    requests(("GET", ADMIN, "/v1beta/accounts/1", b""))
    denied = invoke(account_store, "ga_account", "--name", "accounts/1", granted=False)
    assert denied == ("2 Invalid", None), denied
    requests()

    metadata_store = private("metadata")
    server.replies.append((200, {"name": PROPERTY + "/metadata", "metrics": [{"apiName": "sessions"}]}))
    result = invoke(metadata_store, "ga_metadata", "--name", PROPERTY + "/metadata", "--select", "metrics { apiName }")
    assert result == ("0 Complete", {"metrics": [{"apiName": "sessions"}]}), result
    requests(("GET", DATA, "/v1beta/properties/123/metadata", b""))

    tags_store = private("tags")
    server.replies.append((200, {"tag": [{"path": WORKSPACE + "/tags/10", "name": "fixture"}], "nextPageToken": "next"}))
    result = invoke(tags_store, "gtm_tags", "--parent", WORKSPACE, "--page", '{"nextPageToken":"a+/="}',
                    "--select", "nodes { name } pageInfo { nextPageToken }")
    assert result == ("0 Complete", {"nodes": [{"name": "fixture"}], "pageInfo": {"nextPageToken": "next"}}), result
    requests(("GET", TAG_MANAGER, "/tagmanager/v2/" + WORKSPACE + "/tags?pageToken=a%2B%2F%3D", b""))
    denied = invoke(tags_store, "gtm_tags", "--parent", WORKSPACE, "--page", '{"pageSize":1}')
    assert denied == ("2 Invalid", None), denied
    requests()

    report_store = private("report")
    operation = "ga_run_report"
    input_data = {"dimensions": [{"name": "country"}], "metrics": [{"name": "sessions"}],
                  "dateRanges": [{"startDate": "2025-01-01", "endDate": "2025-01-02"}], "limit": 1}
    first = {"dimensionValues": [{"value": "JP"}], "metricValues": [{"value": "10"}]}
    second = {"dimensionValues": [{"value": "DE"}], "metricValues": [{"value": "12"}]}
    server.replies.extend([(200, {"rows": [first], "rowCount": 2}), (200, {"rows": [second], "rowCount": 2})])
    result = invoke(report_store, operation, "--property", PROPERTY, "--request", json.dumps(input_data))
    assert result == ("0 Complete", {"rows": [first, second], "rowCount": 2}), result
    encoded = lambda data: json.dumps(data, separators=(",", ":"), sort_keys=True).encode()
    report_path = "/v1beta/properties/123:runReport"
    request_pair = (
        ("POST", DATA, report_path, encoded(input_data)),
        ("POST", DATA, report_path, encoded({**input_data, "offset": 1})),
    )
    requests(*request_pair)

    # The report keeps the first page's quota and merges rows from both pages.
    first_quota = {"tokensPerDay": {"consumed": 42, "remaining": 199958}}
    second_quota = {"tokensPerDay": {"consumed": 43, "remaining": 199957}}
    server.replies.extend([
        (200, {"rows": [first], "rowCount": 3, "propertyQuota": first_quota}),
        (200, {"rows": [second], "rowCount": 3, "propertyQuota": second_quota}),
    ])
    offset_input = {**input_data, "offset": 1, "returnPropertyQuota": True}
    result = invoke(report_store, operation, "--property", PROPERTY, "--request", json.dumps(offset_input))
    assert result == ("0 Complete", {"rowCount": 3, "rows": [first, second], "propertyQuota": first_quota}), result
    assert type(result[1]["rowCount"]) is int
    requests(
        ("POST", DATA, report_path, encoded(offset_input)),
        ("POST", DATA, report_path, encoded({**offset_input, "offset": 2})),
    )

    server.replies.extend([
        (200, {"rows": [first], "rowCount": 2}),
        (200, encoded({"rows": [second], "rowCount": 2}) + b"\x00"),
    ])
    rejected_page = invoke(report_store, operation, "--property", PROPERTY, "--request", json.dumps(input_data))
    assert rejected_page == ("1 Partial", None), rejected_page
    requests(*request_pair)

    server.replies.extend([(200, {"rows": [first], "rowCount": 2}), (200, {"rows": [first], "rowCount": 2})])
    stalled = invoke(report_store, operation, "--property", PROPERTY, "--request", json.dumps(input_data))
    assert stalled == ("1 Partial", None), stalled
    requests(*request_pair)
    malformed = invoke(report_store, operation, "--property", PROPERTY, "--request", '{"dimensions":[{"name":7}]}')
    assert malformed == ("2 Invalid", None), malformed
    requests()

    history_store = private("history")
    history_path = "/v1beta/accounts/1:searchChangeHistoryEvents"
    history = "ga_search_change_history_events"
    server.replies.extend([
        (200, {"changeHistoryEvents": [{"id": "first"}], "nextPageToken": "a+/="}),
        (200, {"changeHistoryEvents": [{"id": "second"}]}),
    ])
    result = invoke(history_store, history, "--target-account", "accounts/1", "--request", '{"pageSize":1}')
    assert result == ("0 Complete", {"changeHistoryEvents": [{"id": "first"}, {"id": "second"}],
                                      "nextPageToken": None}), result
    requests(
        ("POST", ADMIN, history_path, b'{"pageSize":1}'),
        ("POST", ADMIN, history_path, b'{"pageSize":1,"pageToken":"a+/="}'),
    )

    for operation, account, parent, host, path, reply in (
        ("ga_create_audience", "aw", PROPERTY, ADMIN, "/v1alpha/properties/123/audiences", {"name": PROPERTY + "/audiences/10"}),
        ("gtm_create_tag", "tw", WORKSPACE, TAG_MANAGER, "/tagmanager/v2/" + WORKSPACE + "/tags", {"path": WORKSPACE + "/tags/10"}),
    ):
        directory = private(operation)
        body = '{"displayName":"Synthetic"}'
        operands = ("--parent", parent, "--body", body)
        intent, confirm = approve(directory, operation, operands, account)
        server.replies.append((200, reply))
        apply_args = (*operands, "--apply", intent, "--confirm", confirm)
        status, receipt = invoke(directory, operation, *apply_args, account=account)
        assert status == "0 Complete" and receipt["durable"] and receipt["resource"] == next(iter(reply.values())), receipt
        requests(("POST", host, path, body.encode()))
        assert invoke(directory, operation, "--status", intent, account=account) == (status, receipt)
        replay, _ = invoke(directory, operation, *apply_args, account=account)
        assert replay == "2 Denied"
        requests()

    assert invoke(root, "ga_create_property", "--plan", account="aw", granted=False) == ("2 Invalid", None)
    requests()
    delete_op = "ga_delete_property"
    delete_args = ("--name", PROPERTY, "--allow-delete")
    delete_store = private("admin-delete")
    intent, confirm = approve(delete_store, delete_op, delete_args, "aa")
    apply_args = ("--apply", intent, "--confirm", confirm, "--confirm-name", PROPERTY)
    assert invoke(delete_store, delete_op, *delete_args, *apply_args, account="aa", cut="expired") == ("2 Denied", None)
    assert invoke(delete_store, delete_op, "--name", "properties/999", "--allow-delete",
                  *apply_args, account="aa") == ("2 Invalid", None)
    reader_store = private("reader-delete")
    assert invoke(reader_store, delete_op, *delete_args, "--plan", account="ar", cut="reader-login") == ("2 Denied", None)
    requests()
    server.replies.append((204, None))
    status, receipt = invoke(delete_store, delete_op, *delete_args, *apply_args, account="aa")
    assert status == "0 Complete" and receipt["resource"] == PROPERTY and receipt["durable"], receipt
    assert receipt["phase"] == receipt["confirmed"] == 1 and len(receipt["evidence"]) == 64
    requests(("DELETE", ADMIN, "/v1alpha/properties/123", b""))
    assert invoke(delete_store, delete_op, *delete_args, *apply_args, account="aa") == ("2 Denied", None)
    assert invoke(delete_store, delete_op, "--allow-delete", "--status", intent, account="aa") == (status, receipt)
    requests()

    for name, reply, expected in (
        ("json-empty", (200, {}), "0 Complete"),
        ("invalid-framing", (204, None, {"Content-Length": "0"}), "1 Unknown"),
        ("error-object", (200, {"error": {"message": "synthetic failure"}}), "1 Unknown"),
    ):
        directory = private(name)
        intent, confirm = approve(directory, delete_op, delete_args, "aa")
        apply_args = ("--apply", intent, "--confirm", confirm, "--confirm-name", PROPERTY)
        server.replies.append(reply)
        status, receipt = invoke(directory, delete_op, *delete_args, *apply_args, account="aa")
        assert status == expected and receipt["phase"] == 1 and receipt["durable"], receipt
        if expected == "0 Complete":
            assert receipt["confirmed"] == 1 and receipt["resource"] == PROPERTY
            assert len(receipt["evidence"]) == 64
        else:
            assert receipt["confirmed"] == 0 and "resource" not in receipt and "evidence" not in receipt
        requests(("DELETE", ADMIN, "/v1alpha/properties/123", b""))
        assert invoke(directory, delete_op, "--allow-delete", "--status", intent, account="aa") == (status, receipt)
        assert invoke(directory, delete_op, *delete_args, *apply_args, account="aa") == ("2 Denied", None)
        requests()

    interrupted = private("interrupted")
    intent, confirm = approve(interrupted, delete_op, delete_args, "aa")
    apply_args = ("--apply", intent, "--confirm", confirm, "--confirm-name", PROPERTY)
    server.replies.append((204, None))
    status, loss = invoke(interrupted, delete_op, *delete_args, *apply_args, account="aa", cut="after-wire")
    assert status == "1 Unknown" and not loss["durable"], loss
    requests(("DELETE", ADMIN, "/v1alpha/properties/123", b""))
    assert invoke(interrupted, delete_op, *delete_args, *apply_args, account="aa") == ("2 Denied", None)
    assert invoke(interrupted, delete_op, "--allow-delete", "--status", intent, account="aa")[0] == "1 Unknown"
    requests()

    saved = private("saved")
    intent, confirm = approve(saved, delete_op, delete_args, "aa", cut="saved")
    apply_args = ("--apply", intent, "--confirm", confirm, "--confirm-name", PROPERTY)
    assert invoke(saved, delete_op, *delete_args, *apply_args, account="aa") == ("2 Denied", None)
    requests()
    server.replies.append((204, None))
    status, receipt = invoke(saved, delete_op, *delete_args, *apply_args, account="aa", cut="saved")
    assert status == "0 Complete" and receipt["durable"], receipt
    requests(("DELETE", ADMIN, "/v1alpha/properties/123", b""))
    assert invoke(saved, delete_op, *delete_args, *apply_args, account="aa", cut="saved-reopen") == ("0 Bound", None)
    requests()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="googleanalytics-", dir=args.work_root) as directory:
        root = Path(directory)
        cert, key = root / "synthetic-cert.pem", root / "synthetic-key.pem"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=googleanalytics-fixture",
             "-addext", "subjectAltName=" + ",".join(f"DNS:{host}" for host in (ADMIN, DATA, TAG_MANAGER)),
             "-out", str(cert), "-keyout", str(key)], check=True, capture_output=True, timeout=20,
        )
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        with HTTPServer(("127.0.0.1", 0), Peer) as server:
            server.socket = context.wrap_socket(server.socket, server_side=True)
            server.requests, server.replies = [], deque()
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                exercise(args.driver.resolve(), cert, root, server)
            finally:
                server.shutdown()
                worker.join()
    print("Google Analytics synthetic wire and recovery probes passed")


if __name__ == "__main__":
    main()
