#!/usr/bin/env python3
"""Offline acceptance through the shipped CLI and Darwin serve test composition."""

import argparse
import base64
from contextlib import contextmanager
import hashlib
import http.client
import json
import os
from pathlib import Path
import sqlite3
import ssl
import subprocess
import tempfile
import threading
import time

from chat_inputs import (
    ENDPOINT, PROVIDERS, Pki, Server, compact, frame, matrix, reply, response, scripts, state, telegram,
)

SERVE = ["events", "serve", "--source-grants", "--remote-sources",
         "--runtime-environment-channel", "stdin"]
TEST = "-tests:main.events_origin_chat_serve"
TOKEN_SLOT = "FIXTURE_CHAT_TOKEN"
WORKER = {
    "id": "chat-worker",
    "nodes": [{"id": "reply", "kind": "plugin", "pluginId": "noko/chat-reply-worker",
               "config": {"textTemplate": "{{input.replyText}}"}}],
    "steps": [{"id": "reply", "nodeId": "reply"}],
}
LITERAL = {
    "format": "noko-local-v1", "id": "local-worker", "entryStepId": "s",
    "nodes": [{"id": "n", "kind": "literal", "text": "observed"}],
    "steps": [{"id": "s", "nodeId": "n"}], "transitions": [],
}
SEND = {
    "telegram": ("sendMessage", "2", {"chat_id": "42", "reply_to_message_id": 2, "text": "Reply: synthetic"}),
    "discord": ("channel.messages.create", "21",
                {"content": "Reply: synthetic", "message_reference": {"message_id": "21"}}),
    "slack": ("chat.postMessage", "30.000002",
              {"channel": "C5", "thread_ts": "30.000002", "text": "Reply: synthetic"}),
}
TIMEOUT = 25


def digest(data):
    return hashlib.sha256(data).hexdigest()


def fields(*parts):
    parts = [p.encode() for p in parts]
    return digest(b"".join(len(p).to_bytes(8, "big") + p for p in parts))


def write(path, value):
    path.write_bytes(value if isinstance(value, bytes) else compact(value))
    path.chmod(0o600)


def wait_for(label, check, child=None):
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        if child is not None and child.poll() is not None:
            raise AssertionError(f"child exited {child.returncode} before {label}")
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {label}")


class Box:
    def __init__(self, root, noko, test, provider, *, custom=False, worker=True):
        self.noko, self.test, self.provider = noko, test, provider
        self.root = root
        root.mkdir()
        home, self.project, tmp = (root / name for name in ("home", "project", "tmp"))
        for directory in (home, self.project, tmp):
            directory.mkdir()
        self.base = root / "custom" if custom else home / ".noko" / "nokoapp"
        self.events = self.base / "events"
        self.events.mkdir(parents=True)
        self.log = self.events / "receipts.jsonl"
        self.db = self.base / "sessions" / "runtime-message-log.sqlite"
        self.env = dict(PATH="/usr/bin:/bin", HOME=str(home), TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
        if custom:
            self.config = home / ".config/noko/config.toml"
            self.config.parent.mkdir(parents=True)
            self.point(self.events)

        self.operation, self.channel, self.token = PROVIDERS[provider]
        self.credential = frame({TOKEN_SLOT: self.token})
        source = dict(id=provider, kind=provider, base_url=ENDPOINT, token_env=TOKEN_SLOT, cursor_path="provider.cursor")
        if provider in ("slack", "discord"):
            source["channel"] = self.channel
        rules = [dict(id="observe", source=provider, workflow=LITERAL["id"], input_template={})]
        if worker:
            rules = [dict(id="reply", source=provider, workflow=WORKER["id"],
                          input_template={"replyText": "Reply: {{ event.payload.text }}"})]
        else:
            rules.append(dict(rules[0], id="observe-too"))
        config = compact({"sources": [source], "rules": rules})
        write(self.events / "events.json", config)
        self.source_grant = self.events / "source-grants.json"
        self.reply_grant = self.events / "reply-grants.json"
        write(self.source_grant, {"version": 2, "grants": [
            dict(source_id=provider, adapter=provider, endpoint=ENDPOINT, operation=self.operation,
                 channels=[self.channel], account="fixture-account", config_sha256=digest(config))
        ]})
        self.registration(worker)

    def point(self, path):
        write(self.config, f"[paths]\nevent_root = {json.dumps(str(path))}\n".encode())

    def registration(self, worker):
        definition = WORKER if worker else LITERAL
        data = compact(definition)
        ident = definition["id"]
        self.command("workflow", "register", "-", data=data)
        if worker:
            detail = json.loads(self.command("workflow", "catalog", "show", ident).stdout)
            self.grant = dict(
                owner="local:owner", source_id=self.provider, source_grants_sha256=digest(self.source_grant.read_bytes()),
                account="fixture-account", channel=self.channel, rule_id="reply", catalog_origin=detail["originId"],
                workflow_id=ident, sequence=int(detail["snapshot"].rsplit("/", 1)[1]), workflow_sha256=digest(data),
                capability=f"{self.provider}.{self.provider}", operation=SEND[self.provider][0],
            )
            self.allow()

    def allow(self, **change):
        write(self.reply_grant, {"version": 1, "grants": [dict(self.grant, **change)]})

    def command(self, *args, data=b"", exit_code=0):
        result = subprocess.run([self.noko, *args], cwd=self.project, env=self.env,
                                input=data, capture_output=True, timeout=TIMEOUT)
        self.output(result.stdout, result.stderr)
        assert result.returncode == exit_code, (args, result.returncode, result.stderr[:800])
        return result

    def output(self, stdout, stderr):
        assert self.token.encode() not in stdout + stderr, "synthetic credential leaked in process output"

    def native(self, peer, ca, *, replies=True, deny=False, limit=0):
        env = dict(self.env, CHAT_INPUT_CA=str(ca), CHAT_INPUT_PORT=str(peer.port),
                   CHAT_INPUT_EXIT="1" if deny else "0", CHAT_ORIGIN_ZERO_DIALS="1" if deny else "0",
                   CHAT_ORIGIN_LIMIT=str(limit) if limit else "", CHAT_ORIGIN_REPLIES="1" if replies else "0")
        return [self.test, TEST], env

    @contextmanager
    def serve(self, invocation, data):
        argv, env = invocation
        # Regular files collect both streams concurrently, including when the
        # parent holds the child at an HTTP or durability boundary.
        with tempfile.TemporaryFile(dir=self.root) as stdin, tempfile.TemporaryFile(dir=self.root) as stdout, \
                tempfile.TemporaryFile(dir=self.root) as stderr:
            stdin.write(data)
            stdin.seek(0)
            with subprocess.Popen(argv, cwd=self.project, env=env, stdin=stdin, stdout=stdout, stderr=stderr) as child:
                def output():
                    # Independent offsets leave the child's output positions alone.
                    streams = [os.pread(f.fileno(), os.fstat(f.fileno()).st_size, 0) for f in (stdout, stderr)]
                    self.output(*streams)
                    return streams

                try:
                    yield child, output
                finally:
                    if child.poll() is None:
                        child.kill()
                    child.wait(timeout=TIMEOUT)
                    output()

    def native_exit(self, peer, ca, *, deny=False, limit=0, replies=True, diagnostic=b"remote source admission refused"):
        with self.serve(self.native(peer, ca, deny=deny, limit=limit, replies=replies), self.credential) as (child, output):
            rc = child.wait(timeout=TIMEOUT)
            stdout, stderr = output()
            assert rc == 0, (rc, stdout[-800:], stderr[-800:])
            assert (b'"ready":true' in stderr) != deny, stderr[-800:]
            if deny:
                assert diagnostic in stderr, stderr[-800:]
            else:
                assert b'"stopped":true' in stdout, stdout[-800:]

    def history(self, verb, *args, **kwargs):
        return self.command("events", verb, "--local-root", str(self.base), "--output", "json", *args, **kwargs)

    def receipts(self):
        return [json.loads(line) for line in self.log.read_bytes().splitlines()]

    def verify_reply(self, expected="delivered"):
        original, = self.receipts()
        event = f"{self.provider}:{SEND[self.provider][1]}"
        key = "evt-" + fields(self.provider, event, "reply")[:32]
        assert original["receipt_id"] == key and original["event_id"] == event, original
        outcome = original["outcome"]
        assert outcome["kind"] == "dispatched", outcome
        session = outcome["session_id"]
        stored, = json.loads(self.history("list", "--receipt-id", key).stdout)["events"]
        assert stored["outcome"] == outcome and stored["envelope"] == original["envelope"], stored
        summary, = json.loads(self.history("replies").stdout)["replies"]
        assert (summary["receipt"], summary["session_id"]) == (key, session), summary
        assert summary["state"] == expected, summary
        assert (summary["delivered_at"] is not None) == (expected == "delivered"), summary
        assert summary["terminal_at"] is not None, summary
        if expected == "delivered":
            assert summary["delivered_at"] == summary["terminal_at"], summary
        attempt_result = "uncertain" if expected == "dispatch_started" else expected
        text = "Reply: synthetic"
        with self.database() as db:
            assert db.execute("PRAGMA journal_mode").fetchone() == ("delete",)
            assert db.execute("SELECT session_id FROM workflow_runtime_snapshots").fetchall() == [(session,)]
            assert db.execute("SELECT session_id,attempt,generation,step,node,text,result "
                              "FROM workflow_inbound_attempts").fetchall() == [
                (session, session, "1", "reply", "reply", text, attempt_result)
            ]
            assert db.execute("SELECT session_id,attempt_id,owner,settled FROM workflow_attempt_proofs").fetchall() == [
                (session, session, "local:owner", int(expected != "dispatch_started"))
            ]
            assert db.execute("SELECT origin,count FROM workflow_inbound_receipt_counts").fetchall() == [
                (self.grant["catalog_origin"], 1)
            ]
            (payload,), = db.execute(
                "SELECT p.payload FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p "
                "USING(root_session_id) WHERE e.root_session_id=? AND e.payload_sha256=p.sha256", (session,),
            ).fetchall()
            payload = json.loads(payload)
            assert payload["stepId"] == "reply" and payload["inputSnapshot"] == {"replyText": text}, payload
            assert payload["acceptedOutput"] == ({
                "when": {"always": True},
                "payload": {"status": "ok", "addon": "noko/chat-reply-worker",
                            "text": text, "replyText": text, "always": True},
            } if expected == "delivered" else None), payload
        return self.log.read_bytes()

    @contextmanager
    def database(self):
        db = sqlite3.connect(self.db.as_uri() + "?mode=ro", uri=True)
        try:
            yield db
        finally:
            db.close()


def ready(output):
    for line in output()[1].splitlines():
        if line.startswith(b'{"ready":true,'):
            return json.loads(line)
    return None


def health(info):
    connection = http.client.HTTPConnection("127.0.0.1", info["port"], timeout=2)
    try:
        connection.request("GET", "/healthz")
        result = connection.getresponse()
        assert result.status == 200 and json.loads(result.read()) == {"ok": True}
    finally:
        connection.close()


class ChatPeer:
    def __init__(self, provider):
        self.provider = provider
        self.auth, sequence = scripts()[provider]
        self.responses = dict(sequence)
        self.baseline, self.fresh, self.idle = [path for path, _ in sequence]
        self.post = {
            "telegram": f"/bot{PROVIDERS['telegram'][2]}/sendMessage",
            "discord": "/channels/5/messages",
            "slack": "/chat.postMessage",
        }.get(provider)
        self.fresh_seen = threading.Event()
        self.release = threading.Event()
        self.release.set()
        self.uncertain = False
        self.reject = False

    def answer(self, request):
        if request["method"] == "POST":
            if self.uncertain:
                return reply(close=True, delay=15)
            if self.provider == "discord":
                return reply(403 if self.reject else 204)
            return response({"ok": not self.reject})
        if request["path"] == self.fresh:
            self.fresh_seen.set()
            self.release.wait(15)
        if request["path"] in self.responses:
            return response(self.responses[request["path"]])
        return reply(400)

    def check(self, peer, expected_body=None):
        with peer.lock:
            requests = list(peer.requests)
        posts = []
        for req in requests:
            auth = [value for key, value in req["headers"] if key.lower() == "authorization"]
            assert auth == ([self.auth] if self.auth else [])
            if req["method"] == "POST":
                assert req["path"] == self.post and json.loads(req["body"]) == expected_body
                headers = {key.lower(): value for key, value in req["headers"]}
                assert headers["content-type"] == "application/json" and "idempotency-key" not in headers
                posts.append(req)
            else:
                assert req["method"] == "GET" and req["path"] in self.responses and not req["body"]
        assert len(posts) == int(expected_body is not None)
        return [r["path"] for r in requests if r["method"] == "GET"]


def reply_journey(box, pki, *, uncertain=False):
    fixture = ChatPeer(box.provider)
    fixture.uncertain = uncertain
    with Server(*pki.leaves["good"], script=fixture.answer) as peer:
        for field, value in (
            ("owner", "fixture-owner"), ("source_grants_sha256", "0" * 64), ("account", "other"),
            ("channel", "other"), ("rule_id", "observe"), ("sequence", box.grant["sequence"] + 1),
            ("workflow_sha256", "0" * 64), ("operation", "sync"),
        ):
            box.allow(**{field: value})
            box.native_exit(peer, pki.ca_pem, deny=True)
        box.reply_grant.unlink()
        box.native_exit(peer, pki.ca_pem, deny=True)
        box.allow()
        assert peer.connections == 0 and not box.log.exists() and not box.db.exists()
        assert not (box.events / "sources.v1").exists()

        fixture.release.clear()
        try:
            with box.serve(box.native(peer, pki.ca_pem, limit=1), box.credential) as (child, output):
                info = wait_for("readiness", lambda: ready(output), child)
                wait_for("fresh request", fixture.fresh_seen.is_set, child)
                # Polling runs on a reader thread; the reply holds the serve
                # owner until the POST returns. Probe before releasing the page.
                health(info)
                if uncertain:
                    fixture.release.set()

                    def post_seen():
                        with peer.lock:
                            return any(r["method"] == "POST" for r in peer.requests)

                    wait_for("POST on wire", post_seen, child)
                    event, = json.loads(box.history("list").stdout)["events"]
                    pending, = json.loads(box.history("replies").stdout)["replies"]
                    assert pending["receipt"] == event["receipt_id"]
                    assert pending["session_id"] == event["outcome"]["session_id"]
                    assert pending["state"] == "dispatch_started" and pending["delivered_at"] is None
                    with box.database() as db:
                        assert db.execute("PRAGMA journal_mode").fetchone() == ("delete",)
                        assert db.execute("SELECT result FROM workflow_inbound_attempts").fetchall() == [("uncertain",)]
                    # The peer has the complete POST and withholds a response.
                    # No successful process cleanup can save a completion.
                    child.kill()
                    assert child.wait(timeout=TIMEOUT) < 0
                else:
                    box.native_exit(peer, pki.ca_pem, deny=True)
                    fixture.release.set()
                    rc = child.wait(timeout=TIMEOUT)
                    assert rc == 0 and b'"stopped":true' in output()[0], (rc, output()[0][-800:])
        finally:
            fixture.release.set()
        if uncertain:
            # Recovery retires the armed head before asking for later updates.
            restart(box, peer, pki, fixture)
        expected = "dispatch_started" if uncertain else "delivered"
        before = box.verify_reply(expected)
        position = state(box.events, box.provider)["position"]
        assert position["batch"] == 2, position
        for _ in range(3 if uncertain else 2):
            restart(box, peer, pki, fixture)
            assert box.verify_reply(expected) == before
            assert state(box.events, box.provider)["position"] == position

        path = box.root / "spoof.json"
        write(path, {"platform": box.provider, "channel": box.channel,
                     "message_id": SEND[box.provider][1], "text": "synthetic"})
        box.command("events", "emit", box.provider, "--event-file", str(path), exit_code=1)
        assert box.log.read_bytes() == before
        gets = fixture.check(peer, SEND[box.provider][2])
        assert gets[:2] == [fixture.baseline, fixture.fresh]
        assert gets[2:] and all(path == fixture.idle for path in gets[2:]), "cursor reopened at the wrong position"
        assert box.token.encode() not in box.db.read_bytes() + before
        if box.provider == "slack":
            wal_writer_refusal(box, peer, pki)
            fixture.check(peer, SEND[box.provider][2])


def restart(box, peer, pki, fixture, *, replies=True, path=None, polls=1):
    with peer.lock:
        start = len(peer.requests)

    def polled():
        with peer.lock:
            return sum(r["path"] == (path or fixture.idle) for r in peer.requests[start:]) >= polls

    with box.serve(box.native(peer, pki.ca_pem, replies=replies), box.credential) as (child, output):
        wait_for("reopened poll", polled, child)
        child.terminate()
        assert child.wait(timeout=TIMEOUT) == 0, output()[1][-800:]
        assert b'"stopped":true' in output()[0]


def overlap(box, pki):
    fixture = ChatPeer(box.provider)
    wanted = None
    if box.provider == "telegram":
        wanted = fixture.idle.replace("offset=13", "offset=14")
        fixture.responses[fixture.idle] = {"ok": True, "result": [telegram(13, 2)]}
        fixture.responses[wanted] = {"ok": True, "result": []}
    if box.provider == "matrix":
        wanted = fixture.idle.replace("since=s%2F2", "since=s%2F3")
        fixture.responses[fixture.idle] = matrix("s/3", "$fresh")
        fixture.responses[wanted] = {"next_batch": "s/3"}
    if box.provider in ("discord", "slack"):
        fixture.responses[fixture.idle] = fixture.responses[fixture.fresh]
    with Server(*pki.leaves["good"], script=fixture.answer) as peer:
        box.native_exit(peer, pki.ca_pem, limit=1, replies=False)
        before = box.log.read_bytes()
        rows = box.receipts()
        assert {r["rule_id"] for r in rows} == {"observe", "observe-too"} and len(rows) == 2
        assert all(r["outcome"]["kind"] == "dispatched" for r in rows)
        for _ in range(2):
            restart(box, peer, pki, fixture, replies=False, path=wanted, polls=1 if wanted else 2)
            assert box.log.read_bytes() == before and not box.db.exists()
        gets = fixture.check(peer)
        assert gets[:2] == [fixture.baseline, fixture.fresh]
        assert all(path in {fixture.idle, wanted} for path in gets[2:])
        if wanted:
            token = "14" if box.provider == "telegram" else "s/3"
            assert state(box.events, box.provider)["position"] == {"batch": 3, "token": token}


def preview(box, *flags):
    with box.serve(([box.noko, *SERVE, *flags], box.env), b"not a control frame\n") as (child, output):
        health(wait_for("preview readiness", lambda: ready(output), child))
        child.terminate()
        assert child.wait(timeout=TIMEOUT) == 0, output()[1][-800:]


def shipped_controls(box):
    # Both suppressions must reach readiness with deliberately malformed stdin.
    # The shipped caller has no test transport and receives no usable secret.
    for flag in ("--read-only", "--dry-run"):
        preview(box, flag)
    assert not (box.events / "sources.v1").exists() and not box.log.exists() and not box.db.exists()
    help_text = box.command("events", "serve", "--help").stdout
    assert b"--remote-sources" in help_text and b"--chat-replies" in help_text
    guide = box.command("help", "events").stdout
    for text in (b"source-grants.json", b"reply-grants.json", b"noko events replies", b"dispatch_started"):
        assert text in guide
    for args in (
        ["events", "serve", "--chat-replies"],
        ["events", "serve", "--remote-sources"],
        [*SERVE, "--remote-sources"],
        [*SERVE, "--chat-replies", "--chat-replies"],
        [*SERVE, "--mock-scenario", "unused.json"],
        ["events", "emit", box.provider, "--remote-sources", "--event-file", "unused.json"],
    ):
        denied = box.command(*args, exit_code=2)
        assert b'"ready":true' not in denied.stderr
    box.source_grant.unlink()
    denied = box.command(*SERVE, data=box.credential, exit_code=1)
    assert b'"ready":true' not in denied.stderr
    assert not (box.events / "sources.v1").exists() and not box.log.exists()


def relay_authority(box):
    endpoint = "https://relay.test"
    uuid, account, scope, host = "signed-fixture", "fixture-relay", "signed", "127.0.0.1:8443"
    config = compact({
        "sources": [dict(id="signed", kind="webhooky", network=True, fetch_uuid=uuid,
                         plugin="webhooky", hook="relay")],
        "rules": [dict(id="observe", source="signed", workflow=LITERAL["id"], input_template={})],
    })
    write(box.events / "events.json", config)
    registrations = box.base / "registrations"
    registrations.mkdir()
    instance = fields("noko.events.relay-registration.v1", str(box.base), "signed", account, endpoint,
                      uuid, "relay.verify", scope, host)
    registration = compact(dict(instance=instance, source="signed", scope=scope, kind="hook",
                                profile="svix-v1", key="AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="))
    write(registrations / instance, registration)
    stock = dict(source_id="signed", adapter="webhooky", account=account, endpoint=endpoint,
                 operation="relay.stream", channels=[], config_sha256=digest(config))
    signed = dict(stock, operation="relay.verify", scope=scope, frame_authority=host,
                  registration_sha256=digest(registration))

    def grant(row):
        return compact({"version": 2, "grants": [row]})

    write(box.source_grant, grant(stock))
    preview(box, "--dry-run")
    write(box.source_grant, grant(signed))
    preview(box, "--read-only")
    malformed = [
        grant({k: v for k, v in signed.items() if k != "frame_authority"}),
        grant(signed).replace(b'"frame_authority":', b'"frame_authority":"127.0.0.1:8443","frame_authority":'),
        grant(dict(stock, frame_authority=host)),
    ]
    malformed.extend(grant(dict(signed, frame_authority=value)) for value in (
        "relay.test:8443", "256.0.0.1:8443", "127.0.0.1:0", "127.0.0.1:65536",
        "127.0.0.1:8444",  # Well-formed, but resolves to a different private registration.
    ))
    for raw in malformed:
        write(box.source_grant, raw)
        denied = box.command(*SERVE, "--read-only", exit_code=1)
        assert b'"ready":true' not in denied.stderr
    assert not (box.events / "sources.v1").exists() and not box.log.exists()


class RelayPeer(Server):
    """Send a complete record, lose a partial record, then redeliver both."""

    def __init__(self, *args, reopening=False):
        self.reopening = reopening
        self.drained = threading.Event()
        super().__init__(*args)

    @staticmethod
    def wire(record):
        data = json.dumps(record, ensure_ascii=False, separators=(",", ":")).encode()
        assert len(data) < 126
        return bytes((0x82, len(data))) + data

    @classmethod
    def record(cls, number):
        return cls.wire({"t": 1, "fetched": False, "payload": {"n": number, "text": "あ"}})

    def _answer(self, conn, request):
        with self.lock:
            self.requests.append(request)
            attempt = len(self.requests)
        headers = {name.lower(): value for name, value in request["headers"]}
        if attempt > (1 if self.reopening else 2) or "sec-websocket-key" not in headers:
            return
        nonce = headers["sec-websocket-key"].encode()
        accept = base64.b64encode(hashlib.sha1(nonce + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
        upgrade = (b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n")
        first = self.wire({"t": 1, "fetched": False, "payload": {"text": "あ", "n": 9007199254740992}})
        second = self.record(9007199254740993)
        if self.reopening:
            # Replay an older settled identity first, then the last settled
            # identity. Neither can consume a fresh local batch or the limit.
            conn.sendall(upgrade + first + second + self.record(9007199254740994))
        elif attempt == 1:
            for byte in upgrade + first + second[:-1]:
                conn.sendall(bytes([byte]))
            return
        else:
            overlap = self.wire({"payload": {"n": 9007199254740992, "text": "あ"}, "t": 1, "fetched": False})
            conn.sendall(upgrade + overlap + second)
        # The socket's existing bound applies while the owner settles the
        # final head. Only a client shutdown completes the fixture.
        try:
            if conn.recv(1):
                return
        except (ConnectionResetError, ssl.SSLEOFError):
            pass
        self.drained.set()


def relay_run(box, pki, data, *, reopening=False):
    with RelayPeer(*pki.leaves["good"], reopening=reopening) as peer:
        env = dict(box.env, CHAT_INPUT_CA=str(pki.ca_pem), CHAT_INPUT_PORT=str(peer.port), CHAT_INPUT_EXIT="0")
        test = "events_origin_relay_reopen" if reopening else "events_origin_relay_stream"
        with box.serve(([box.test, f"-tests:main.{test}"], env), data) as (child, output):
            def checked_output():
                stdout, stderr = output()
                assert all(secret not in stdout + stderr for secret in (b"fixture-api-key", b"fixture-api-secret"))
                return stdout, stderr

            try:
                rc = child.wait(timeout=TIMEOUT)
            except subprocess.TimeoutExpired as exc:
                stdout, stderr = checked_output()
                with peer.lock:
                    counts = (len(peer.requests), peer.connections)
                raise AssertionError((counts, stdout[-800:], stderr[-800:])) from exc
            stdout, stderr = checked_output()
            assert rc == 0 and b'"stopped":true' in stdout, (rc, stdout[-800:], stderr[-800:])
            assert b'"ready":true' in stderr
            gap = b"relay disconnected; an upstream delivery gap is possible"
            assert stderr.count(gap) == (0 if reopening else 1)
        with peer.lock:
            requests = list(peer.requests)
        expected = 1 if reopening else 2
        assert len(requests) == expected and peer.connections == expected
        keys = []
        for request in requests:
            headers = {name.lower(): value for name, value in request["headers"]}
            assert request["method"] == "GET" and request["path"] == "/_ws/fixture" and request["body"] == b""
            assert headers["authorization"] == "Bearer fixture-api-key:fixture-api-secret"
            assert headers["upgrade"].lower() == "websocket"
            assert headers["sec-websocket-version"] == "13"
            keys.append(base64.b64decode(headers["sec-websocket-key"], validate=True))
        assert all(len(key) == 16 for key in keys) and len(set(keys)) == expected
    assert peer.drained.is_set(), "relay subscription did not shut down after settlement"


def relay_resume(box, pki):
    source = dict(id="relay", kind="webhooky", network=True, fetch_uuid="fixture", plugin="webhooky", hook="relay")
    config = compact(dict(sources=[source], rules=[
        dict(id="observe", source="relay", workflow=LITERAL["id"], input_template={})
    ]))
    write(box.events / "events.json", config)
    write(box.source_grant, {"version": 2, "grants": [
        dict(source_id="relay", adapter="webhooky", config_sha256=digest(config), account="fixture",
             endpoint=ENDPOINT, operation="relay.stream", channels=[])
    ]})
    data = frame(dict(WEBHOOKY_BASE_URL=ENDPOINT, WEBHOOKY_API_KEY="fixture-api-key",
                      WEBHOOKY_API_SECRET="fixture-api-secret"))
    relay_run(box, pki, data)
    rows = box.receipts()
    assert [row["envelope"]["payload"] for row in rows] == [
        {"n": 9007199254740992, "text": "あ"}, {"n": 9007199254740993, "text": "あ"}
    ]
    assert all(row["outcome"]["kind"] == "dispatched" for row in rows)
    expected = []
    for number in (9007199254740992, 9007199254740993):
        canonical = ('{"n":%d,"text":"あ"}.1' % number).encode()
        expected.append("relay:" + digest(canonical))
    assert [r["event_id"] for r in rows] == expected and len({r["receipt_id"] for r in rows}) == 2
    assert state(box.events, "relay")["position"] == {"batch": 2, "token": expected[-1]}
    assert not box.db.exists()

    before = box.log.read_bytes()
    relay_run(box, pki, data, reopening=True)
    assert box.log.read_bytes().startswith(before)
    old, fresh = box.receipts()[:2], box.receipts()[2:]
    assert old == rows and len(fresh) == 1
    third, = fresh
    next_id = "relay:" + digest('{"n":9007199254740994,"text":"あ"}.1'.encode())
    assert third["event_id"] == next_id and third["outcome"]["kind"] == "dispatched"
    assert third["envelope"]["payload"] == {"n": 9007199254740994, "text": "あ"}
    assert state(box.events, "relay")["position"] == {"batch": 3, "token": next_id}
    assert not box.db.exists()


def wal_writer_refusal(box, peer, pki):
    # Start from the DB and log created by serve. An independent connection
    # owns the WAL; the public read and reply writer must leave it untouched.
    before = box.log.read_bytes()
    events = box.history("list").stdout
    first, = json.loads(box.history("replies").stdout)["replies"]
    db = sqlite3.connect(box.db, isolation_level=None)
    wal = box.db.with_name(box.db.name + "-wal")
    try:
        assert db.execute("PRAGMA journal_mode=WAL").fetchone() == ("wal",)
        db.execute("UPDATE workflow_inbound_receipt_state SET created_at=created_at+1")
        assert wal.stat().st_size > 0
        files = {path: path.read_bytes() for path in (box.db, wal)}
        denied = box.history("replies", exit_code=1)
        assert b"journal state" in denied.stderr and not denied.stdout
        assert box.history("list").stdout == events
        box.native_exit(peer, pki.ca_pem, deny=True)
        assert all(path.read_bytes() == content for path, content in files.items())
        assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0] == 0
    finally:
        db.close()
    assert not wal.exists() and box.db.read_bytes()[18:20] == b"\x02\x02"
    closed = box.db.read_bytes()
    after, = json.loads(box.history("replies").stdout)["replies"]
    assert after == dict(first, created_at=first["created_at"] + 1)
    assert box.history("list").stdout == events
    box.native_exit(peer, pki.ca_pem, deny=True)
    assert box.db.read_bytes() == closed and not wal.exists() and box.log.read_bytes() == before


def reply_root_refusal(box, pki):
    # A copied configuration cannot move custody to a differently named event
    # root or through a linked ancestor.
    other = box.root / "different"
    other.mkdir()
    for name in ("events.json", "source-grants.json", "reply-grants.json"):
        write(other / name, (box.events / name).read_bytes())
    with Server(*pki.leaves["good"]) as peer:
        box.point(other)
        box.native_exit(peer, pki.ca_pem, deny=True, diagnostic=b"")
        linked = box.root / "linked"
        linked.symlink_to(box.base, target_is_directory=True)
        box.point(linked / "events")
        box.native_exit(peer, pki.ca_pem, deny=True, diagnostic=b"")
        assert peer.connections == 0 and not box.db.exists()
        assert not (other / "sources.v1").exists() and not (box.root / "sessions").exists()


def stale_restore(box, pki):
    ident = WORKER["id"]

    def head():
        return json.loads(box.command("workflow", "catalog", "show", ident).stdout)

    first = head()
    second_worker = dict(WORKER, nodes=[
        dict(WORKER["nodes"][0], config={"textTemplate": "Edited reply"})
    ])
    box.command("workflow", "register", "-", "--overwrite", data=compact(second_worker))
    second = head()
    box.command("workflow", "catalog", "restore", ident, first["snapshot"], "--expected", second["snapshot"],
                "--request", "00000000000000000000000000000017", "--reason", "offline event origin fixture")
    third = head()
    assert third["revision"] == first["revision"] and third["instance"] == first["instance"]
    assert len({first["snapshot"], second["snapshot"], third["snapshot"]}) == 3
    with Server(*pki.leaves["good"]) as peer:
        box.native_exit(peer, pki.ca_pem, deny=True)
        assert peer.connections == 0 and not box.db.exists() and not box.log.exists()


def rejected_send(box, pki):
    fixture = ChatPeer(box.provider)
    fixture.reject = True
    with Server(*pki.leaves["good"], script=fixture.answer) as peer:
        box.native_exit(peer, pki.ca_pem, limit=1)
        before = box.verify_reply("rejected")
        position = state(box.events, box.provider)["position"]
        assert position["batch"] == 2, position
        restart(box, peer, pki, fixture)
        assert box.verify_reply("rejected") == before
        assert state(box.events, box.provider)["position"] == position
        gets = fixture.check(peer, SEND[box.provider][2])
        assert gets[:2] == [fixture.baseline, fixture.fresh]
        assert gets[2:] and all(path == fixture.idle for path in gets[2:])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--noko", required=True, type=Path)
    parser.add_argument("--test", required=True, type=Path)
    parser.add_argument("--scratch", required=True, type=Path)
    parser.add_argument("--lane", choices=("all", "sources", "relay", "replies"), default="all")
    args = parser.parse_args()
    assert __debug__
    os.umask(0o077)
    noko, test = (str(path.resolve(strict=True)) for path in (args.noko, args.test))
    with tempfile.TemporaryDirectory(dir=args.scratch.resolve(strict=True), prefix="event-origins-") as work:
        root = Path(work)
        pki = Pki.generate(root)
        if args.lane in ("all", "sources"):
            for provider in PROVIDERS:
                overlap(Box(root / f"{provider}-overlap", noko, test, provider, worker=False), pki)
            shipped_controls(Box(root / "cli", noko, test, "telegram", worker=False))
        if args.lane in ("all", "relay"):
            relay = Box(root / "relay", noko, test, "telegram", worker=False)
            relay_authority(relay)
            relay_resume(Box(root / "relay-resume", noko, test, "telegram", worker=False), pki)
            help_text = relay.command("events", "serve", "--help").stdout
            assert b"relay.stream" in help_text and b"relay.verify" in help_text
        if args.lane in ("all", "replies"):
            reply_root_refusal(Box(root / "root", noko, test, "telegram", custom=True), pki)
            stale_restore(Box(root / "restore-grant", noko, test, "telegram"), pki)
            for provider in SEND:
                reply_journey(Box(root / f"{provider}-reply", noko, test, provider, custom=provider == "slack"), pki)
            reply_journey(Box(root / "lost-reply", noko, test, "telegram"), pki, uncertain=True)
            for provider in SEND:
                rejected_send(Box(root / f"{provider}-rejected-reply", noko, test, provider), pki)
    print(f"Native event origin checks passed for {args.lane}")


if __name__ == "__main__":
    main()
