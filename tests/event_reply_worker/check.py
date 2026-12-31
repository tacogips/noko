"""Drive E2 through native register, serve, list and replies on loopback TLS.

Arguments are a native Noko CLI, the process fixture built with
EES_REPLY_TEST_CUTS and only events_reply_process_fixture selected, and
a new private work directory. No database rows are seeded.
"""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import selectors
import subprocess
import sys
import time
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from pki import Pki
from server import Server, reply


HOST = "api.fixture.test"
TOKEN = "fixture-token"
BOT = "123:reply_fixture"
NOW = int(time.time()) - 5


def encode(value):
    return json.dumps(value, separators=(",", ":")).encode()


def put(path, value):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as file:
        file.write(value if isinstance(value, bytes) else encode(value))


def new_dir(path):
    path.mkdir(mode=0o700, parents=True)
    return path


def identity(*fields):
    digest = hashlib.sha256()
    for field in fields:
        data = field.encode("utf-8")
        digest.update(len(data).to_bytes(8, "big"))
        digest.update(data)
    return digest.hexdigest()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def json_reply(value):
    return reply(200, encode(value))


PLATFORMS = {
    "telegram": ("42", "11", "getUpdates", "sendMessage"),
    "discord": ("42", "11", "channel.messages", "channel.messages.create"),
    "slack": ("C42", f"{NOW}.0090", "conversations.history", "chat.postMessage"),
}


class Fixture:
    def __init__(self, root, cli, fixture, platform, custom=False):
        self.cli, self.fixture = cli, fixture
        self.platform = platform
        self.channel, self.target, self.read, self.write = PLATFORMS[platform]
        self.token = BOT if platform == "telegram" else TOKEN
        self.home = new_dir(root / "home")
        self.project = new_dir(root / "project")
        self.tmp = new_dir(root / "tmp")
        self.base = root / "custom" if custom else self.home / ".noko/nokoapp"
        self.events = new_dir(self.base / "events")
        self.db = self.base / "sessions/runtime-message-log.sqlite"
        self.log = self.events / "receipts.jsonl"
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home),
                    "TMPDIR": str(self.tmp), "TMP": str(self.tmp), "TEMP": str(self.tmp),
                    "OTEL_SDK_DISABLED": "true"}
        if custom:
            config = new_dir(self.home / ".config/noko")
            put(config / "config.toml", f'[paths]\nevent_root = "{self.events}"\n'.encode())
        self.workflow = self.project / "worker.json"
        put(self.workflow, {
            "id": "reply-fixture",
            "nodes": [
                {"id": "data", "kind": "plugin", "pluginId": "noko/json-compose", "version": "1",
                 "config": {"payload": {"replyText": "{{text}}", "continue": True}}},
                {"id": "reply", "kind": "plugin", "pluginId": "noko/chat-reply-worker",
                 "config": {"textTemplate": "Reply: {{inbox.latest.output.payload.replyText}}"}},
            ],
            "steps": [
                {"id": "data", "nodeId": "data", "transitions": [{"toStepId": "reply"}]},
                {"id": "reply", "nodeId": "reply"},
            ],
        })
        self.call("workflow", "register", self.workflow.name)
        shown = json.loads(self.call("workflow", "catalog", "show", "reply-fixture"))
        origin, _, sequence = shown["snapshot"].rpartition("/")
        source = {"id": "src", "kind": platform, "base_url": f"https://{HOST}",
                  "token_env": "REPLY_TOKEN", "cursor_path": "src.cursor"}
        if platform != "telegram":
            source["channel"] = self.channel
        config = self.events / "events.json"
        put(config, {"sources": [source], "rules": [
            {"id": "reply-rule", "source": "src", "workflow": "reply-fixture",
             "input_template": {"text": "{{event.payload.text}}"}},
        ]})
        source_grants = self.events / "source-grants.json"
        put(source_grants, {"version": 2, "grants": [
            {"source_id": "src", "adapter": platform, "config_sha256": digest(config),
             "account": "fixture-account", "endpoint": source["base_url"], "operation": self.read,
             "channels": [self.channel]},
        ]})
        self.grant = {"owner": "local:owner", "source_id": "src", "source_grants_sha256": digest(source_grants),
                      "account": "fixture-account", "channel": self.channel, "rule_id": "reply-rule",
                      "catalog_origin": origin, "workflow_id": "reply-fixture", "sequence": int(sequence),
                      "workflow_sha256": digest(self.workflow), "capability": f"{platform}.src", "operation": self.write}
        self.set_grant()

    def set_grant(self, rows=None):
        put(self.events / "reply-grants.json", {"version": 1, "grants": [self.grant] if rows is None else rows})

    def call(self, *args, status=0):
        result = subprocess.run([self.cli, *args], cwd=self.project, env=self.env, input=b"",
                                capture_output=True, timeout=20)
        assert result.returncode == status, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout

    def serve(self, server, ca, *, cut="", mode="serve", status=0):
        old = len(server.requests)
        env = self.env | {
            "NOKO_REPLY_TEST_MODE": mode, "NOKO_REPLY_TEST_CUT": cut,
            "NOKO_REPLY_TEST_PORT": str(server.port), "NOKO_REPLY_TEST_CA": str(ca),
        }
        if mode == "preview":
            self.preview(env)
        else:
            result = subprocess.run(
                [self.fixture], cwd=self.project, env=env,
                input=encode({"generation": 7, "values": {"REPLY_TOKEN": self.token}}) + b"\n",
                capture_output=True, timeout=30,
            )
            assert result.returncode == status, (self.platform, cut, result.returncode, result.stdout, result.stderr)
            assert self.token.encode() not in result.stdout + result.stderr
        return server.requests[old:]

    def preview(self, env):
        with subprocess.Popen([self.fixture], cwd=self.project, env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            observed = b""
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(child.stdout, selectors.EVENT_READ)
                    end = time.monotonic() + 15
                    while b'"ready":true' not in observed and time.monotonic() < end:
                        if not selector.select(max(0, end - time.monotonic())):
                            break
                        data = os.read(child.stdout.fileno(), 4096)
                        if not data:
                            break
                        observed += data
                assert b'"ready":true' in observed, observed
                child.terminate()
                _, errors = child.communicate(timeout=10)
                assert child.returncode == 0, (child.returncode, observed, errors)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.communicate()

    def peer(self, pki, response):
        def exchange(request):
            if request["method"] == "POST":
                return response
            params = parse_qs(urlsplit(request["path"]).query)
            if self.platform == "telegram":
                offset = params["offset"][0]
                item = {"update_id": 11, "message": {"chat": {"id": 42}, "message_id": 11,
                        "text": "synthetic", "from": {"id": 9, "is_bot": False}}}
                rows = [{"update_id": 10}] if offset == "-1" else [item] if offset == "11" else []
                return json_reply({"ok": True, "result": rows})
            if self.platform == "discord":
                item = {"id": "11", "channel_id": "42", "author": {"id": "9", "bot": False},
                        "content": "synthetic", "mentions": []}
                return json_reply([item] if params.get("after") == ["0"] else [])
            stamp = self.target if "oldest" in params else f"{NOW}.0000"
            item = {"ts": stamp, "user": "U9", "text": "synthetic"}
            return json_reply({"ok": True, "messages": [item], "has_more": False,
                               "response_metadata": {"next_cursor": ""}})
        return Server(*pki.leaves["good"], exchange)

    def claim(self):
        with sqlite3.connect(f"{self.db.as_uri()}?mode=ro", uri=True) as db:
            assert db.execute("PRAGMA journal_mode").fetchone() == ("delete",)
            rows = db.execute("SELECT session_id,outcome,delivered_at,terminal_at FROM workflow_inbound_receipt_state").fetchall()
            assert len(rows) <= 1, rows
            return rows[0] if rows else None

    def checkpoint(self):
        raw = (self.events / "sources.v1" / identity("src")).read_bytes()
        checksum, wire = raw.split(b"\n", 1)
        assert hashlib.sha256(wire).hexdigest().encode() == checksum
        return json.loads(wire)

    def check_post(self, request):
        text = "Reply: synthetic"
        if self.platform == "telegram":
            path = f"/bot{self.token}/sendMessage"
            body = {"chat_id": self.channel, "reply_to_message_id": int(self.target), "text": text}
        elif self.platform == "discord":
            path = f"/channels/{self.channel}/messages"
            body = {"content": text, "message_reference": {"message_id": self.target}}
        else:
            path = "/chat.postMessage"
            body = {"channel": self.channel, "thread_ts": self.target, "text": text}
        assert request["path"] == path and json.loads(request["body"]) == body, request

    def check_public(self, outcome, expected_steps):
        ident, actual, delivered, terminal = self.claim()
        assert ident.startswith("session-") and actual == outcome and terminal is not None
        assert (delivered is not None) == (outcome == "delivered")
        rows = [json.loads(line) for line in self.log.read_bytes().splitlines()]
        assert len(rows) == 1, rows
        row = rows[0]
        assert row["outcome"] == {"kind": "dispatched", "session_id": ident}
        assert row["receipt_id"] == "evt-" + identity("src", row["event_id"], "reply-rule")[:32]
        checkpoint = self.checkpoint()
        assert not checkpoint["armed"] and checkpoint["batch"] == "" and checkpoint["position"]["batch"] == 2
        listing = self.call("events", "list", "--local-root", str(self.base), "--output", "json")
        replies = self.call("events", "replies", "--local-root", str(self.base), "--output", "json")
        state = {"no_effect": b"rejected", "uncertain": b"dispatch_started"}.get(outcome, outcome.encode())
        assert ident.encode() in listing and ident.encode() in replies and state in replies, (listing, replies)
        with sqlite3.connect(f"{self.db.as_uri()}?mode=ro", uri=True) as db:
            payloads = [json.loads(row[0]) for row in db.execute(
                "SELECT p.payload FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p "
                "USING(root_session_id) WHERE e.payload_sha256=p.sha256 ORDER BY e.ordinal")]
            assert [p["stepId"] for p in payloads] == expected_steps, payloads
            if outcome == "delivered":
                assert payloads[-1]["acceptedOutput"] == {
                    "when": {"continue": True, "always": True},
                    "payload": {"status": "ok", "addon": "noko/chat-reply-worker",
                                "text": "Reply: synthetic", "replyText": "Reply: synthetic", "always": True},
                }


def posts(requests):
    return [request for request in requests if request["method"] == "POST"]


def case(root, cli, runner, pki, platform, *, cut="", outcome="delivered", custom=False):
    f = Fixture(root, cli, runner, platform, custom)
    if outcome == "rejected":
        response = json_reply({"ok": False})
    elif outcome == "uncertain" and not cut:
        response = reply(200, b'{"ok":true}', cut_after=4)
    else:
        response = reply(204) if platform == "discord" else json_reply({"ok": True})
    with f.peer(pki, response) as peer:
        before = f.serve(peer, pki.ca_pem, cut=cut, status=86 if cut else 0)
        if cut:
            pending = f.checkpoint()
            assert pending["armed"] and pending["position"]["batch"] == 1
            initial = f.claim()
            if cut == "witnessed":
                assert initial is None and not f.log.read_bytes()
            else:
                assert initial[1] == ("uncertain" if cut in ("fenced", "response") else "pending")
                assert initial[3] is None
                assert bool(f.log.read_bytes()) == (cut != "admitted")
            if cut == "admitted":
                f.set_grant([f.grant | {"operation": "getUpdates"}])
                assert not f.serve(peer, pki.ca_pem, mode="refused")
                assert f.claim() == initial and f.checkpoint() == pending
                f.set_grant()
            resumed = f.serve(peer, pki.ca_pem)
            if cut != "witnessed":
                assert not resumed, resumed
        else:
            resumed = []
        sent = posts(before + resumed)
        assert len(sent) == (0 if cut in ("admitted", "projected", "activated", "fenced") else 1)
        for request in sent:
            f.check_post(request)
        steps = [] if outcome == "no_effect" else ["data", "reply"]
        f.check_public(outcome, steps)


def denied(root, cli, runner, pki):
    f = Fixture(root, cli, runner, "telegram")
    with f.peer(pki, json_reply({"ok": True})) as peer:
        assert not f.serve(peer, pki.ca_pem, mode="preview")
        assert not f.db.exists() and not f.log.exists()
        original = f.grant.copy()
        changes = {"owner": "other", "source_id": "other", "source_grants_sha256": "0" * 64,
                   "account": "other", "channel": "41", "rule_id": "other",
                   "catalog_origin": "0" * 32 + "/reply-fixture", "workflow_id": "other",
                   "sequence": original["sequence"] + 1, "workflow_sha256": "0" * 64,
                   "capability": "telegram.other", "operation": "getUpdates"}
        for key, replacement in changes.items():
            f.set_grant([original | {key: replacement}])
            assert not f.serve(peer, pki.ca_pem, mode="refused")
            assert not f.db.exists() and not f.log.exists()
        f.set_grant([original, original])
        assert not f.serve(peer, pki.ca_pem, mode="refused")
        assert peer.connections == 0
        forged = f.project / "manual.json"
        put(forged, {"source_id": "src", "event_id": "src:11", "occurred_at": NOW,
                     "payload": {"platform": "telegram", "channel": "42", "message_id": "11", "text": "synthetic"}})
        result = f.call("events", "emit", "src", "--file", str(forged))
        assert b"dispatched" not in result and not f.db.exists()



def observation_only(root, cli, runner, pki):
    f = Fixture(root, cli, runner, "telegram")
    workflow = f.project / "observe.json"
    put(workflow, {"format": "noko-local-v1", "id": "observe", "entryStepId": "s",
                   "nodes": [{"id": "literal", "kind": "literal", "text": "Observed"}],
                   "steps": [{"id": "s", "nodeId": "literal"}], "transitions": []})
    f.call("workflow", "register", workflow.name)
    config = f.events / "events.json"
    definition = json.loads(config.read_bytes())
    definition["rules"].append({"id": "observe", "source": "src", "workflow": "observe", "input_template": {}})
    put(config, definition)
    grants = f.events / "source-grants.json"
    source = json.loads(grants.read_bytes())
    source["grants"][0]["config_sha256"] = digest(config)
    put(grants, source)
    f.set_grant([])
    with f.peer(pki, json_reply({"ok": True})) as peer:
        assert not posts(f.serve(peer, pki.ca_pem))
    assert f.claim() is None
    rows = [json.loads(line) for line in f.log.read_bytes().splitlines()]
    assert {row["rule_id"]: row["outcome"]["kind"] for row in rows} == {
        "reply-rule": "failed", "observe": "dispatched",
    }

def main():
    os.umask(0o077)
    cli, runner, work = (Path(arg).resolve() for arg in sys.argv[1:])
    work.mkdir(mode=0o700)
    pki = Pki.generate(work, domain=HOST)
    for platform in PLATFORMS:
        case(work / platform, cli, runner, pki, platform, custom=platform == "discord")
    for cut, outcome in [("witnessed", "delivered"), ("admitted", "no_effect"), ("projected", "no_effect"),
                         ("activated", "no_effect"), ("fenced", "uncertain"), ("response", "uncertain")]:
        case(work / cut, cli, runner, pki, "telegram", cut=cut, outcome=outcome)
    case(work / "rejected", cli, runner, pki, "telegram", outcome="rejected")
    case(work / "lost-response", cli, runner, pki, "telegram", outcome="uncertain")
    denied(work / "denied", cli, runner, pki)
    observation_only(work / "observe", cli, runner, pki)
    print("Native event reply worker and process recovery checks passed")


if __name__ == "__main__":
    main()
