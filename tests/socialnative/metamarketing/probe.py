#!/usr/bin/env python3
"""Exercise Meta Marketing against a private TLS peer and durable broker."""
import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
from threading import Lock, Thread


HISTORICAL_OPERATIONS = (
    "ads.ad-accounts.list", "ads.ad-accounts.get",
    "ads.campaigns.list", "ads.campaigns.get", "ads.ad-sets.list", "ads.ad-sets.get",
    "ads.ads.list", "ads.ads.get", "ads.ad-creatives.list", "ads.ad-creatives.get",
    "ads.insights.read", "graph.get", "graph.collect", "ads.campaign.create",
    "ads.campaign.update", "ads.adset.create", "ads.adset.update", "ads.ad.create",
    "ads.ad.update", "ads.adcreative.create", "ads.adcreative.update",
    "generic.write", "graph.post", "plan.apply", "ads.campaign.delete",
    "ads.adset.delete", "ads.ad.delete", "ads.adcreative.delete", "generic.delete",
)
OPERATIONS = (*HISTORICAL_OPERATIONS, "plan.reconcile")
PAUSED = '{"status":"PAUSED"}'
CAMPAIGN = ("ads.campaign.create", "--account", "fw", "--grant", "ads.campaign.create",
            "--target-account", "act_123", "--body", PAUSED)
CONFIRM = ("--confirm-account", "act_123", "--confirm-path", "act_123/campaigns",
           "--confirm-status", "PAUSED")
GRAPH = ("graph.get", "--account", "fr", "--grant", "graph.get",
         "--api-version", "v25.0", "--path", "act_123/campaigns")
COLLECT = ("graph.collect", "--account", "fr", "--grant", "graph.collect",
           "--api-version", "v25.0", "--path", "act_123/campaigns",
           "--max-pages", "2", "--max-items", "10", "--max-bytes", "65536")
DELETE = ("ads", "campaigns", "delete", "--account", "fd", "--grant",
          "ads.campaign.delete", "--id", "123")
DELETIONS = (
    ("ads.campaign.delete", ("ads", "campaigns", "delete"), "ads.campaigns.delete"),
    ("ads.adset.delete", ("ads", "ad-sets", "delete"), "ads.ad-sets.delete"),
    ("ads.ad.delete", ("ads", "ads", "delete"), "ads.ads.delete"),
    ("ads.adcreative.delete", ("ads", "ad-creatives", "delete"), "ads.ad-creatives.delete"),
    ("generic.delete", ("graph", "delete"), "graph.delete"),
)
FIRST_PAGE = "/v25.0/act_123/campaigns?fields=id%2Cname"
SECOND_PAGE = "/v25.0/act_123/campaigns?after=two&fields=id%2Cname"


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def do_GET(self):
        self.exchange()

    def do_POST(self):
        self.exchange()

    def do_DELETE(self):
        self.exchange()

    def exchange(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        with self.server.lock:
            self.server.requests.append((self.command, self.path, body, self.headers.get("Host"),
                                         self.headers.get("Authorization")))
            config = self.server.config
            if config == "retry":
                self.server.config = "plain"
        status = 200
        if self.command == "DELETE":
            reply = b'{"success":true}'
        elif self.command == "POST":
            reply = b'{"id":"456"}'
        elif config == "proof":
            reply = self.server.proof_reply
        elif config == "retry":
            status, reply = 503, b'{"error":{"code":2}}'
        elif config == "duplicate":
            reply = br'{"data":[],"d\u0061ta":[]}'
        elif config == "collect" and self.path == FIRST_PAGE:
            reply = json.dumps({"data": [{"id": "1", "Client-Secret": "private"}],
                                "paging": {"next": "https://graph.facebook.com/v25.0/"
                                                   "act_123/campaigns?fields=id%2Cname&after=two"}},
                               separators=(",", ":")).encode()
        elif config == "collect":
            reply = b'{"data":[{"id":"2","name":"synthetic-token"}]}'
        elif config == "wrong-next":
            reply = b'{"data":[],"paging":{"next":"https://graph.facebook.com/v25.0/123?after=two"}}'
        elif config == "wrong-origin":
            reply = (b'{"data":[],"paging":{"next":"https://synthetic.invalid/v25.0/'
                     b'act_123/campaigns?after=two"}}')
        elif config == "next-token":
            reply = (b'{"data":[],"paging":{"next":"https://graph.facebook.com/v25.0/'
                     b'act_123/campaigns?after=two&access_token=hidden"}}')
        else:
            reply = b'{"data":[{"id":"456"}]}'
        if config == "lost":
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
            return
        self.send_response(status)
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def log_message(self, *_args):
        pass


def exercise(driver, root, ca, server):
    def invoke(folder, *arguments, fault="none"):
        result = subprocess.run(
            [driver, str(folder), str(ca), str(server.server_port), fault, *arguments],
            check=True, capture_output=True, text=True, timeout=20,
        )
        return result.stdout.strip().splitlines()

    def fixture(name):
        folder = root / name
        folder.mkdir(mode=0o700)
        for part in ("broker", "anchor", "effects", "files"):
            (folder / part).mkdir(mode=0o700)
        invoke(folder, "seed")
        return folder

    def observe(expected):
        with server.lock:
            events = server.requests[:]
            server.requests.clear()
        assert all(host == "graph.facebook.com" and auth == "Bearer synthetic-token"
                   for _, _, _, host, auth in events), events
        assert [(method, path, body) for method, path, body, _, _ in events] == expected, events

    def approve(folder, command=CAMPAIGN):
        response = invoke(folder, *command, "--plan")
        assert response[0] == "Complete", response
        plan, approval = map(json.loads, response[1:])
        assert plan["liability"] == 0
        assert approval["issued"] == 1000 and approval["expires"] == 1300
        assert len(approval["intent"]) == 32 and len(approval["confirm"]) == 64
        return approval

    def launch(folder, approval, command=CAMPAIGN, confirm=CONFIRM, *, fault="none"):
        return invoke(folder, *command, *confirm, "--apply", approval["intent"],
                      "--confirm", approval["confirm"], fault=fault)

    def status(folder, approval, command=CAMPAIGN[:5]):
        return invoke(folder, *command, "--status", approval["intent"])

    discovered = subprocess.run([driver, "discover"], check=True, capture_output=True,
                                text=True, timeout=10).stdout.splitlines()
    assert tuple(discovered[:29]) == HISTORICAL_OPERATIONS, discovered
    assert tuple(discovered) == OPERATIONS, discovered
    assert invoke(fixture("broker"), "broker-check") == ["broker verified"]

    media = fixture("media")
    media_file = media / "files" / "media"
    media_file.write_bytes(b"x" * 65537)
    media_file.chmod(0o600)
    assert invoke(media, "media-preview") == ["media preview verified"]
    assert invoke(media, "media-preview", fault="grow") == ["media preview verified"]
    observe([])

    reads = fixture("reads")
    for bad in ("%61ccess_token=x", "q=%zz", "a=1&%61=2", "METHOD=post"):
        assert invoke(reads, *GRAPH, "--query", bad) == ["Invalid"], bad
    assert invoke(reads, *GRAPH, "--grant", "graph.get") == ["Invalid"]
    assert invoke(reads, *GRAPH[:2], "fw", *GRAPH[3:])[0] == "Denied"
    assert invoke(reads, *GRAPH[:-1], "act_999/campaigns")[0] == "Denied"
    observe([])
    server.config = "retry"
    assert invoke(reads, *GRAPH, "--query", "fields=id,name")[0] == "Complete"
    observe([("GET", FIRST_PAGE, b"")] * 2)
    server.config = "collect"
    response = invoke(reads, *COLLECT, "--query", "fields=id%2cname")
    assert response[0] == "Complete", response
    result = json.loads(response[1])
    assert result["pages"] == 2 and result["itemCount"] == 2 and result["bytes"] > 0
    assert result["items"] == [{"id": "1", "Client-Secret": "[REDACTED]"},
                               {"id": "2", "name": "[REDACTED]"}], result
    observe([("GET", FIRST_PAGE, b""), ("GET", SECOND_PAGE, b"")])
    for invalid in ("duplicate", "wrong-next", "wrong-origin", "next-token"):
        server.config = invalid
        response = invoke(reads, *COLLECT)
        assert response == ["Partial"], (invalid, response)
        observe([("GET", "/v25.0/act_123/campaigns", b"")])
    server.config = "plain"
    for flag, ceiling in (("--max-pages", 1000), ("--max-items", 1000000), ("--max-bytes", 67108864)):
        at = COLLECT.index(flag) + 1
        maximum = (*COLLECT[:at], str(ceiling), *COLLECT[at+1:])
        assert invoke(reads, *maximum)[0] == "Complete"
        observe([("GET", "/v25.0/act_123/campaigns", b"")])
        assert invoke(reads, *COLLECT[:at], str(ceiling + 1), *COLLECT[at+1:]) == ["Invalid"]
        observe([])

    plans = fixture("offline-plan")
    command = ("graph", "post", "--account", "offline", "--grant", "graph.post",
               "--target-account", "act_123", "--path", "act_123/campaigns", "--body", PAUSED,
               "--plan-out", "pause.json", "--create-grant", "pause.json")
    assert invoke(plans, *command) == ["Complete"]
    snapshot = (plans / "files" / "pause.json").read_bytes()
    record = json.loads(snapshot)
    field_hashes = [hashlib.sha256(value.encode()).hexdigest()
                    for value in ("act_123", "act_123/campaigns", PAUSED)]
    digest = hashlib.sha256("|".join([*field_hashes, "1000"]).encode()).hexdigest()
    assert record == {"schema": 5, "ad_account": "act_123", "operation": "act_123/campaigns",
                      "payload": PAUSED, "created_at": 1000, "digest": digest}, record
    assert invoke(plans, *command) == ["Unknown"]
    assert (plans / "files" / "pause.json").read_bytes() == snapshot
    observe([])
    file_apply = ("plan.apply", "--account", "fw", "--grant", "plan.apply",
                  "--target-account", "act_123", "--api-version", "v25.0",
                  "--input", "pause.json", "--read-grant", "pause.json")
    assert invoke(plans, *file_apply, "--plan", fault="rollback") == ["Denied"]
    assert invoke(plans, *file_apply, "--plan", fault="plan-age-900")[0] == "Complete"
    assert invoke(plans, *file_apply, "--plan", fault="plan-age-901") == ["Denied"]
    observe([])
    approval = approve(plans, file_apply)
    payload = plans / "files" / "pause.json"
    payload.write_bytes(snapshot.replace(b"PAUSED", b"ACTIVE"))
    assert launch(plans, approval, file_apply)[0] == "Denied"
    payload.write_bytes(snapshot)
    # Even restoring the same bytes changed the sealed inode timestamps.
    assert launch(plans, approval, file_apply)[0] == "Denied"
    approval = approve(plans, file_apply)
    assert launch(plans, approval, file_apply)[0] == "Complete"
    observe([("POST", "/v25.0/act_123/campaigns", PAUSED.encode())])

    for fault in ("pending-synced", "pending-claimed", "record-installed", "head-installed",
                  "head-committed", "claimed", "accepted", "receipt", "lost-reply"):
        area = fixture(f"plan-file-{fault}")
        assert invoke(area, *command) == ["Complete"]
        permit = approve(area, file_apply)
        observe([])
        if fault == "lost-reply":
            server.config = "lost"
        try:
            assert launch(area, permit, file_apply, fault=fault)[0] == "Unknown", fault
        finally:
            server.config = "plain"
        expected = "Complete" if fault == "receipt" else "Unknown"
        for _ in range(2):
            assert status(area, permit, file_apply[:5])[0] == expected, fault
        assert launch(area, permit, file_apply)[0] == expected, fault
        observe([("POST", "/v25.0/act_123/campaigns", PAUSED.encode())]
                if fault in ("accepted", "receipt", "lost-reply") else [])

    writes = fixture("writer")
    for body in ('{"status":"ACTIVE"}', '{"status":"PAUSED","budget":1}',
                 '{"status":"PAUSED","status":"PAUSED"}', '{"status":{"value":"PAUSED"}}'):
        assert invoke(writes, *CAMPAIGN[:-1], body, "--plan") == ["Denied"], body
    permit = approve(writes)
    observe([])
    assert launch(writes, permit, fault="no-broker")[0] == "Denied"
    assert launch(writes, permit, fault="rollback")[0] == "Unsent"
    assert launch(writes, permit, fault="expired")[0] == "Unsent"
    assert launch(writes, permit)[0] == "Complete"
    assert status(writes, permit)[0] == "Complete"
    assert launch(writes, permit)[0] == "Complete"
    observe([("POST", "/v25.0/act_123/campaigns", PAUSED.encode())])

    for fault in ("pending-synced", "pending-claimed", "record-installed", "head-installed",
                  "head-committed", "claimed", "accepted", "receipt"):
        area = fixture(f"cut-{fault}")
        permit = approve(area)
        assert launch(area, permit, fault=fault)[0] == "Unknown", fault
        expected = "Complete" if fault == "receipt" else "Unknown"
        assert status(area, permit)[0] == expected
        assert status(area, permit)[0] == expected
        assert launch(area, permit)[0] == expected
        observe([("POST", "/v25.0/act_123/campaigns", PAUSED.encode())]
                if fault in ("accepted", "receipt") else [])

    diverged = fixture("diverged")
    permit = approve(diverged)
    assert launch(diverged, permit)[0] == "Complete"
    observe([("POST", "/v25.0/act_123/campaigns", PAUSED.encode())])
    (diverged / "anchor" / ".local").unlink()
    assert status(diverged, permit)[0] == "Unknown"
    another = approve(diverged)
    assert launch(diverged, another)[0] == "Denied"
    observe([])

    deleter = fixture("deleter")
    permit = approve(deleter, DELETE)
    assert launch(deleter, permit, DELETE, ("--confirm-id", "456")) == ["Invalid"]
    assert launch(deleter, permit, DELETE, ("--confirm-id", "123"))[0] == "Complete"
    assert launch(deleter, permit, DELETE, ("--confirm-id", "123"))[0] == "Complete"
    observe([("DELETE", "/v25.0/123", b"")])

    for grant, words, dotted in DELETIONS:
        generic = grant == "generic.delete"
        target = ("--api-version", "v25.0", "--path", "123") if generic else ("--id", "123")
        echo = "--confirm-path" if generic else "--confirm-id"
        for number, selector in enumerate(((grant,), words, (dotted,))):
            area = fixture(f"{grant}-{number}")
            base = (*selector, "--account", "fd", "--grant", grant)
            command = (*base, *target)
            permit = approve(area, command)
            observe([])
            for wrong_grant in (dotted, "", "*", "instagram.upload",
                                *(other for other, _, _ in DELETIONS if other != grant)):
                assert invoke(area, *base[:-1], wrong_grant, *target, "--plan") == ["Invalid"]
            for malformed in ((*command, "--grant", grant), (*command, "--surplus", "123"),
                              (*command, "--apply", permit["intent"]), (*selector, *base[len(selector):-2], *target)):
                assert invoke(area, *malformed, "--plan") == ["Invalid"]
            wrong_alias = (*selector, "--account", "fw", "--grant", grant, *target)
            assert invoke(area, *wrong_alias, "--plan") == ["Denied"]
            assert launch(area, permit, command, (echo, "456")) == ["Invalid"]
            observe([])
            assert launch(area, permit, command, (echo, "123"))[0] == "Complete"
            assert launch(area, permit, command, (echo, "123"))[0] == "Complete"
            assert status(area, permit, base)[0] == "Complete"
            observe([("DELETE", "/v25.0/123", b"")])

    for proof_kind, expected in (("effect", "Complete"), ("no-effect", "Unsent")):
        area = fixture(proof_kind)
        permit = approve(area, DELETE)
        server.config = "lost"
        assert launch(area, permit, DELETE, ("--confirm-id", "123"))[0] == "Unknown"
        observe([("DELETE", "/v25.0/123", b"")])
        server.config = "proof"
        server.proof_reply = json.dumps({"intent": "0"*32, "id": "123", "phase": 1,
                                         "verified": proof_kind}).encode()
        assert invoke(area, "proof", permit["intent"])[0] == "Unknown"
        observe([("GET", "/v25.0/123?fields=id,status", b"")])
        server.proof_reply = json.dumps({"intent": permit["intent"], "id": "123", "phase": 1,
                                         "verified": proof_kind}).encode()
        assert invoke(area, "proof", permit["intent"])[0] == expected
        observe([("GET", "/v25.0/123?fields=id,status", b"")])
        assert invoke(area, "proof", permit["intent"])[0] == expected
        observe([])
        if proof_kind == "no-effect":
            unlinked = approve(area, DELETE)
            assert launch(area, unlinked, DELETE, ("--confirm-id", "123"))[0] == "Unknown"
            observe([])
            linked = (*DELETE, "--previous", permit["intent"])
            new = approve(area, linked)
            assert launch(area, new, linked, ("--confirm-id", "123"))[0] == "Complete"
            observe([("DELETE", "/v25.0/123", b"")])
        server.config = "plain"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="metamarketing-", dir=args.work_root) as folder:
        root = Path(folder).resolve()
        ca, key = root / "peer.pem", root / "peer.key"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=synthetic-meta", "-addext", "subjectAltName=DNS:graph.facebook.com",
             "-keyout", str(key), "-out", str(ca)], check=True, capture_output=True, timeout=20,
        )
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(ca, key)
        with HTTPServer(("127.0.0.1", 0), Peer) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            server.lock, server.requests, server.config = Lock(), [], "plain"
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                exercise(args.driver.resolve(), root, ca, server)
            finally:
                server.shutdown()
                worker.join()
    print("Meta Marketing native synthetic peer probes passed")


if __name__ == "__main__":
    main()
