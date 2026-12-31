#!/usr/bin/env python3
"""Drive the production TikTok Business parser, policy, wire and journal offline."""
import argparse
import datetime
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
from threading import Lock, Thread
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds

HOST = "business-api.tiktok.com"
PREFIX = "/open_api/v1.3/"
NOW = int(datetime.datetime(2026, 1, 31, 12, tzinfo=datetime.timezone.utc).timestamp())
LIST = {"list": [{"advertiser_id": "123", "name": "synthetic-token"},
                 {"advertiser_id": "999", "name": "must only appear in setup"}]}


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def exchange(self):
        size = int(self.headers.get("Content-Length", "0"))
        observed = (self.command, self.headers.get("Host"), self.path, self.rfile.read(size),
                    self.headers.get("Access-Token"), self.headers.get("Content-Type"))
        with self.server.lock:
            self.server.requests.append(observed)
            reply = self.server.reply
            status = self.server.next_status
            self.server.next_status = 200
        if reply is None:
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
            return
        self.send_response(status)
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    do_GET = do_POST = exchange

    def log_message(self, *_args):
        pass


def run_probe(driver, root, ca, server, noko=None):
    def invoke(mode, *args, now=NOW, folder=root):
        result = subprocess.run(
            [str(driver), str(folder), str(ca), str(server.server_port), str(now),
             mode, *args], check=True, text=True, capture_output=True, timeout=15,
        )
        return result.stdout.splitlines()

    def reply(data, code=0, request_id="fixt-123"):
        server.reply = json.dumps({"code": code, "data": data, "request_id": request_id}).encode()

    def seen():
        with server.lock:
            result, server.requests = server.requests, []
        for _, host, _, _, token, _ in result:
            assert host == HOST and token == "synthetic-token"
        return result

    def read(op, *flags, mode="standalone", now=NOW):
        return invoke(mode, op, "--account", "br", "--grant", op, *flags, now=now)

    def approved(op, resource="456", status="DISABLE", mode="standalone", predecessor=None):
        args = [op, "--account", "bw", "--grant", op, "--advertiser-id", "123",
                "--resource-id", resource, "--resource-family", "MANUAL", "--status", status]
        if predecessor is not None:
            args.extend(("--after-receipt", predecessor))
        response = invoke(mode, *args, "--plan")
        assert response[0] == "Complete 0 true", response
        details = json.loads(response[-1])
        assert details["expires"] - details["issued"] == 300
        assert not seen()
        return args, details

    def apply(args, details, mode="standalone", assertion="DISABLE", **options):
        return invoke(mode, *args, "--apply", details["intent"], "--confirm", details["confirm"],
                      "--confirm-status", assertion, **options)

    reply(LIST)
    assert not invoke("seed", "-")
    setup = seen()
    assert len(setup) == 3
    for meth, _, uri, body, _, _ in setup:
        url = urlsplit(uri)
        assert meth == "GET" and not body and url.path == PREFIX + "oauth2/advertiser/get/"
        assert parse_qs(url.query) == {"app_id": ["321"], "secret": ["synthetic-app+secret"]}

    output = read("advertisers.list", "--related-grant", "advertisers.list@app")
    assert output[0] == "Complete 1 false"
    assert json.loads(output[1])["data"]["list"] == [{"advertiser_id": "123", "name": "[REDACTED]"}]
    assert len(seen()) == 1
    assert read("advertisers.list", "--related-grant", "advertisers.list@br")[0] == "Invalid 0 false"
    assert not seen()

    assert read("advertisers.get", "--advertiser-id", "123")[0] == "Complete 1 false"
    request, = seen()
    url = urlsplit(request[2])
    assert url.path == PREFIX + "advertiser/info/"
    query = parse_qs(url.query)
    assert json.loads(query.pop("fields")[0]) == ["advertiser_id", "name", "status", "timezone", "currency"]
    assert query == {"advertiser_ids": ['["123"]']}
    assert read("advertisers.get", "--advertiser-id", "999")[0] == "Denied 0 false"
    assert not seen()
    reply({"list": [{"advertiser_id": "999"}]})
    assert read("advertisers.get", "--advertiser-id", "123")[0] == "Partial 1 false"
    assert len(seen()) == 1

    page = {"page": 1, "page_size": 1, "total_page": 1, "total_number": 1}
    for operation, endpoint, field, expected_fields in (
        ("campaigns.list", "campaign/get/", "campaign_ids",
         ["campaign_id", "campaign_name", "operation_status", "secondary_status", "create_time", "modify_time"]),
        ("adgroups.list", "adgroup/get/", "adgroup_ids",
         ["adgroup_id", "campaign_id", "adgroup_name", "operation_status", "secondary_status", "create_time", "modify_time"]),
        ("ads.list", "ad/get/", "ad_ids",
         ["ad_id", "adgroup_id", "campaign_id", "ad_name", "operation_status", "secondary_status", "create_time", "modify_time"]),
    ):
        reply({"list": [{"advertiser_id": "123"}], "page_info": page})
        assert read(operation, "--advertiser-id", "123", "--ids", "456", "--page-size", "1")[0] == "Complete 1 false"
        request, = seen()
        url = urlsplit(request[2])
        assert url.path == PREFIX + endpoint
        query = parse_qs(url.query)
        assert json.loads(query.pop("fields")[0]) == expected_fields
        assert json.loads(query.pop("filtering")[0]) == {field: ["456"]}
        assert query == {"advertiser_id": ["123"], "page": ["1"], "page_size": ["1"]}
    assert invoke("standalone", "ads.list", "--account", "br", "--grant", "campaigns.list",
                  "--advertiser-id", "123")[0] == "Invalid 0 false"
    assert invoke("standalone", "ads.list", "--account", "bw", "--grant", "ads.list",
                  "--advertiser-id", "123")[0] == "Denied 0 false"
    assert read("ads.list", "--advertiser-id", "123", "--ids", "456,456")[0] == "Invalid 0 false"
    assert read("ads.list", "--request", '{"advertiser_id":"123","advertiser_id":"999"}')[0] == "Invalid 0 false"
    assert read("ads.list", "--request", '{"advertiser_id":"123"}', "--advertiser-id", "123")[0] == "Invalid 0 false"
    assert not seen()
    reply({"list": [{}], "page_info": page | {"total_page": 2}})
    assert read("ads.list", "--advertiser-id", "123", "--page-size", "1")[0] == "Partial 1 false"
    assert len(seen()) == 1

    report = {"advertiser_id": "123", "start_date": "2026-01-01", "end_date": "2026-01-31",
              "data_level": "AUCTION_ADVERTISER", "dimensions": ["advertiser_id"], "metrics": ["spend"],
              "page_size": 1}
    reply({"list": [{}], "page_info": page})
    assert read("reports.integrated", "--request", json.dumps(report))[0] == "Complete 1 false"
    request, = seen()
    url = urlsplit(request[2])
    assert url.path == PREFIX + "report/integrated/get/"
    query = parse_qs(url.query)
    assert json.loads(query.pop("dimensions")[0]) == ["advertiser_id"]
    assert json.loads(query.pop("metrics")[0]) == ["spend"]
    assert query == {"advertiser_id": ["123"], "start_date": ["2026-01-01"], "end_date": ["2026-01-31"],
                     "report_type": ["BASIC"], "data_level": ["AUCTION_ADVERTISER"], "page": ["1"], "page_size": ["1"]}
    for invalid in (report | {"start_date": "2025-12-31"}, report | {"metrics": ["spend", "spend"]}):
        assert read("reports.integrated", "--request", json.dumps(invalid))[0] == "Invalid 0 false"
    midnight = int(datetime.datetime(2026, 1, 31, tzinfo=datetime.timezone.utc).timestamp())
    assert read("reports.integrated", "--request", json.dumps(report), now=midnight-1)[0] == "Invalid 0 false"
    assert not seen()
    assert read("reports.integrated", "--request", json.dumps(report), now=midnight)[0] == "Complete 1 false"
    assert len(seen()) == 1
    file = root / "report.json"
    file.write_text(json.dumps(report))
    file.chmod(0o600)
    flags = ["--advertiser-id", "123", "--input", "report.json", "--read-grant", "report.json"]
    assert read("reports.integrated", *flags)[0] == "Complete 1 false"
    assert len(seen()) == 1
    file.unlink()
    file.symlink_to(ca)
    assert read("reports.integrated", *flags)[0] == "Invalid 0 false"
    assert not seen()

    for operation, endpoint, key in (
        ("campaigns.status.update", "campaign/status/update/", "campaign_ids"),
        ("adgroups.status.update", "adgroup/status/update/", "adgroup_ids"),
        ("ads.status.update", "ad/status/update/", "ad_ids"),
    ):
        args, details = approved(operation)
        assert apply(args, details, assertion="ENABLE")[0] == "Invalid 0 false"
        assert not seen()
        reply({"updated": 1})
        result = apply(args, details)
        assert result[0] == "Complete 1 true"
        assert json.loads(result[1])["request_id"] == "fixt-123"
        method, _, uri, body, _, content_type = seen()[0]
        expected = {"advertiser_id": "123", "operation_status": "DISABLE", key: ["456"]}
        if key == "adgroup_ids":
            expected["allow_partial_success"] = False
        assert (method, uri, json.loads(body), content_type) == ("POST", PREFIX + endpoint, expected, "application/json")
        assert apply(args, details)[0] == "Complete 0 true"
        assert invoke("standalone", operation, "--account", "bw", "--grant", operation,
                      "--status", details["intent"])[0] == "Complete 0 true"
        assert not seen()

    repeated, next_approval = approved(operation, status="ENABLE", predecessor=details["intent"])
    reply({"updated": 1, "operation_status": "ENABLE", "ad_ids": ["456"]})
    assert apply(repeated, next_approval, assertion="ENABLE")[0] == "Complete 1 true"
    assert len(seen()) == 1
    competing, competing_approval = approved(operation, predecessor=details["intent"])
    assert apply(competing, competing_approval)[0].startswith("Unknown 0 ")
    assert not seen()

    operation = "campaigns.status.update"
    for resource, data in (("457", {"updated": 1, "failed_count": 1}), ("458", {"updated": 2}), ("459", None)):
        args, details = approved(operation, resource)
        if data is None:
            server.reply = None
        else:
            reply(data)
        result = apply(args, details)
        assert result[0].startswith("Unknown 1 "), result
        assert len(seen()) == 1
        reopened = invoke("standalone", operation, "--account", "bw", "--grant", operation,
                          "--status", details["intent"])
        assert reopened[0].startswith("Unknown 0 "), reopened
        blocked = invoke("standalone", *args, "--plan", "--after-receipt", details["intent"])
        assert blocked[0] == "Invalid 0 false", blocked
        new_args, new_details = approved(operation, resource, status="ENABLE")
        assert apply(new_args, new_details, assertion="ENABLE")[0].startswith("Unknown 0 ")
        assert not seen()

    expired, expired_review = approved(operation, "461")
    assert apply(expired, expired_review, now=NOW+300)[0] == "Unsent 0 false"
    assert apply(expired, expired_review, now=NOW-1)[0] == "Unsent 0 false"
    assert not seen()

    # A read transient is retryable. Mutation loss above never reissues the POST.
    reply({"list": [], "page_info": {"page": 1, "page_size": 100, "total_page": 0, "total_number": 0}})
    server.next_status = 429
    assert read("campaigns.list", "--advertiser-id", "123")[0] == "Complete 2 false"
    assert len(seen()) == 2

    args, details = approved(operation, "460", mode="saved-preview")
    assert apply(args, details, mode="wrong-snapshot")[0] == "Denied 0 false"
    assert apply(args, details)[0] == "Denied 0 false"
    assert not seen()
    reply({"updated": 1, "campaign_ids": ["460"], "operation_status": "DISABLE"})
    assert apply(args, details, mode="saved-run")[0] == "Complete 1 true"
    assert len(seen()) == 1
    assert apply(args, details, mode="saved-reopen")[0] == "Bound 0 true"
    assert apply(args, details, mode="wrong-store")[0] == "Denied 0 false"
    assert not seen()
    reply(LIST)
    assert not invoke("replace", "-")
    assert len(seen()) == 1
    assert apply(args, details, mode="saved-reopen")[0] == "Denied 0 false"
    assert not seen()

    if noko is not None:
        cli_probe(noko, root, invoke, seen, reply)


def cli_probe(noko, root, invoke, seen, reply):
    home = root / "isolated-home"
    home.mkdir(mode=0o700)
    private = home / ".noko"
    private.mkdir(mode=0o700)
    app = private / "nokoapp"
    app.mkdir(mode=0o700)
    family = app / "tiktok-business"
    family.mkdir(mode=0o700)
    env = {"HOME": str(home), "PATH": os.defpath, "TMPDIR": str(root)}
    for child in ("config", "store", "project"):
        (home / child).mkdir(mode=0o700)

    def cli(*argv, good=True):
        command_env = env.copy()
        if argv[0] == "workflow" or "--snapshot" in argv:
            with fixture_fds(home) as fds:
                fd_env(command_env, fds)
                result = subprocess.run([str(noko), *argv], cwd=home, env=command_env,
                                        pass_fds=fds, text=True, capture_output=True, timeout=15)
        else:
            result = subprocess.run([str(noko), *argv], cwd=root, env=command_env, text=True,
                                    capture_output=True, timeout=15)
        assert (result.returncode == 0) == good, result
        return result.stdout

    catalog = json.loads(cli("connector", "tiktok-business", "catalog", "show"))
    assert len(catalog["operations"]) == 9
    help_text = cli("connector", "tiktok-business", "campaigns.status.update", "--help", "--operation")
    assert "noko.connector.tiktok-business.campaigns.status.update" in help_text
    assert "--confirm-status" in help_text
    assert not cli("connector", "tiktok-business", "--help", "--operation", good=False)
    legacy = family / "profiles.json"
    legacy.write_text(json.dumps({"schemaVersion": 1, "profiles": [
        {"id": "br", "capability": "reader", "apiVersion": "v1.3",
         "accessTokenEnvironmentVariable": "UNUSED_SYNTHETIC_TOKEN",
         "advertiserIds": ["123"], "operations": ["campaigns.list"]}
    ]}))
    legacy.chmod(0o600)
    assert json.loads(cli("connector", "tiktok-business", "config", "validate")) == {"valid": True}
    reply(LIST)
    assert not invoke("seed", "-", folder=app, now=int(datetime.datetime.now(datetime.timezone.utc).timestamp()))
    assert len(seen()) == 3
    definition = home / "project" / "saved-tiktok.json"
    definition.write_text(json.dumps({
        "format": "noko-plan-2", "id": "tiktok-status-only", "entryStepId": "start",
        "nodes": [{"id": "begin", "kind": "literal", "text": "starting"},
                  {"id": "pause", "kind": "native", "native": {
            "op": "tiktok-business.campaigns.status.update", "version": 1, "account": "bw",
            "operands": {"advertiserId": "123", "resourceId": "456",
                         "resourceFamily": "MANUAL", "status": "DISABLE"},
        }}],
        "steps": [{"id": "start", "nodeId": "begin"}, {"id": "change", "nodeId": "pause"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "change"}}],
    }))
    # Registration resolves components beneath the granted project directory.
    cli("workflow", "catalog", "init")
    cli("workflow", "register", definition.name, "--output", "json")
    token = json.loads(cli("workflow", "catalog", "show", "tiktok-status-only"))["snapshot"]
    command = ("connector", "tiktok-business", "campaigns", "status", "update",
               "--account", "bw", "--grant", "campaigns.status.update", "--plan",
               "--snapshot", token, "--step", "change")
    output = cli(*command)
    assert "advertiser=123 resource=456 family=MANUAL status=DISABLE" in output
    assert json.loads(output.splitlines()[-1])["intent"]
    cli(*command, "--resource-id", "999", good=False)
    assert not seen()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", type=Path, required=True)
    parser.add_argument("--noko", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="tiktokbusiness-", dir=args.work_root) as tmp:
        root = Path(tmp).resolve()
        ca, key = root / "peer.pem", root / "peer.key"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-days", "1", "-subj", "/CN=offline-tiktok-peer",
                        "-addext", f"subjectAltName=DNS:{HOST}", "-keyout", str(key), "-out", str(ca)],
                       check=True, capture_output=True, timeout=20)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(ca, key)
        with HTTPServer(("127.0.0.1", 0), Peer) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            server.lock, server.requests, server.reply, server.next_status = Lock(), [], None, 200
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                run_probe(args.driver.resolve(), root, ca, server, args.noko.resolve() if args.noko else None)
            finally:
                server.shutdown()
                worker.join()
    print("TikTok Business offline fixture journeys passed")


if __name__ == "__main__":
    main()
