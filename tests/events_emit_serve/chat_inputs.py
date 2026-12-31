"""Exercise the installed Darwin events serve composition with loopback TLS."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from pki import DOMAIN, Pki
from server import Server, reply

ENDPOINT = f"https://{DOMAIN}"
PROVIDERS = {
    "telegram": ("getUpdates", "42", "123:synthetic_telegram"),
    "discord": ("channel.messages", "5", "synthetic_discord"),
    "slack": ("conversations.history", "C5", "synthetic_slack"),
    "matrix": ("sync", "!fixture:example.test", "synthetic_matrix"),
}
ROOM = PROVIDERS["matrix"][1]
TEST = "main.events_chat_primary_serve_loopback"


def compact(value):
    return json.dumps(value, separators=(",", ":")).encode()


def frame(values):
    return compact({"generation": 7, "values": values}) + b"\n"


def response(value):
    return reply(body=compact(value), headers=[("Content-Type", "application/json")])


def telegram(update, message, chat=42):
    return {"update_id": update, "message": {
        "chat": {"id": chat}, "message_id": message, "from": {"id": 9}, "text": "synthetic",
    }}


def discord(message):
    return {"id": str(message), "channel_id": "5", "author": {"id": "9"}, "content": "synthetic"}


def slack(stamp):
    return {"ok": True, "messages": [{"ts": stamp, "user": "U9", "text": "synthetic"}]}


def matrix(next_batch, message):
    return {"next_batch": next_batch, "rooms": {"join": {ROOM: {"timeline": {"events": [
        {"event_id": message, "type": "m.room.message", "content": {"body": "synthetic"}},
    ]}}}}}


def scripts():
    telegram_root = f"/bot{PROVIDERS['telegram'][2]}/getUpdates"
    return {
        "telegram": ("", [
            (f"{telegram_root}?offset=-1&limit=1&timeout=0", {"ok": True, "result": [telegram(10, 1)]}),
            (f"{telegram_root}?offset=11&limit=100&timeout=25", {"ok": True, "result": [
                telegram(11, 2), telegram(12, 3, chat=99),
            ]}),
            (f"{telegram_root}?offset=13&limit=100&timeout=25", {"ok": True, "result": []}),
        ]),
        "discord": ("Bot " + PROVIDERS["discord"][2], [
            ("/channels/5/messages?limit=1", [discord(20)]),
            ("/channels/5/messages?after=20&limit=100", [discord(21)]),
            ("/channels/5/messages?after=21&limit=100", []),
        ]),
        "slack": ("Bearer " + PROVIDERS["slack"][2], [
            ("/conversations.history?channel=C5&inclusive=false&limit=1", slack("30.000001")),
            ("/conversations.history?channel=C5&inclusive=false&limit=200&oldest=30.000001", slack("30.000002")),
            ("/conversations.history?channel=C5&inclusive=false&limit=200&oldest=30.000002", {"ok": True, "messages": []}),
        ]),
        "matrix": ("Bearer " + PROVIDERS["matrix"][2], [
            ("/_matrix/client/v3/sync?timeout=30000", matrix("s/1", "$historical")),
            ("/_matrix/client/v3/sync?timeout=30000&since=s%2F1", {
                "next_batch": "s/2", "rooms": {"join": {
                    **matrix("s/2", "$fresh")["rooms"]["join"],
                    "!other:example.test": {"timeline": {"events": [{"event_id": "$outside"}]}},
                }},
            }),
            ("/_matrix/client/v3/sync?timeout=30000&since=s%2F2", {"next_batch": "s/2"}),
        ]),
    }


def configure(events):
    sources, rules, grants, values = [], [], [], {}
    for name, (operation, channel, token) in PROVIDERS.items():
        credential = name.upper() + "_CHAT_TOKEN"
        source = dict(id=name, kind=name, base_url=ENDPOINT, token_env=credential, cursor_path=f"{name}.cursor")
        if name in ("discord", "slack"):
            source["channel"] = channel
        sources.append(source)
        rules.append(dict(id=f"{name}-rule", source=name, workflow="event-chat-fixture", input_template={}))
        grants.append(dict(source_id=name, adapter=name, account=f"{name}-account", endpoint=ENDPOINT,
                           operation=operation, channels=[channel]))
        values[credential] = token
    config = compact({"sources": sources, "rules": rules})
    (events / "events.json").write_bytes(config)
    for grant in grants:
        grant["config_sha256"] = hashlib.sha256(config).hexdigest()
    (events / "source-grants.json").write_bytes(compact({"version": 2, "grants": grants}))
    return values


def run(binary, args, project, env, data=b"", timeout=45):
    command = [str(binary), *args]
    result = subprocess.run(command, env=env, cwd=project, input=data, capture_output=True, timeout=timeout)
    assert result.returncode == 0, (command, result.returncode, result.stdout, result.stderr)
    for _, _, secret in PROVIDERS.values():
        assert secret.encode() not in result.stdout + result.stderr, "fixture credentials leaked"
    return result


def state(events, source):
    name = source.encode()
    key = hashlib.sha256(len(name).to_bytes(8, "big") + name).hexdigest()
    checksum, payload = (events / "sources.v1" / key).read_bytes().split(b"\n", 1)
    assert hashlib.sha256(payload).hexdigest().encode() == checksum
    return json.loads(payload)


def exercise(noko, test, scratch):
    home, project, tmp = [scratch / name for name in ("home", "project", "tmp")]
    events = home / ".noko" / "nokoapp" / "events"
    events.mkdir(parents=True)
    project.mkdir()
    tmp.mkdir()
    env = dict(PATH="/usr/bin:/bin", HOME=str(home), TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    values = configure(events)
    definition = compact({
        "format": "noko-local-v1", "id": "event-chat-fixture", "entryStepId": "s",
        "nodes": [{"id": "n", "kind": "literal", "text": "synthetic"}],
        "steps": [{"id": "s", "nodeId": "n"}], "transitions": [],
    })
    run(noko, ["workflow", "register", "-"], project, env, definition)
    help_text = run(noko, ["events", "serve", "--help"], project, env).stdout
    for name in PROVIDERS:
        assert name.encode() in help_text, name

    plans = scripts()
    responses = {path: body for _, steps in plans.values() for path, body in steps}
    pki = Pki.generate(scratch)
    with Server(*pki.leaves["good"], script=lambda req: response(responses[req["path"]])
                if req["path"] in responses else reply(400)) as peer:
        env.update(CHAT_INPUT_CA=str(pki.ca_pem), CHAT_INPUT_PORT=str(peer.port))

        def serve(mode, status, credentials):
            result = run(test, [f"-tests:{TEST}"], project,
                         dict(env, CHAT_INPUT_MODE=mode, CHAT_INPUT_EXIT=str(status)), frame(credentials))
            if status == 0:
                assert b'"ready":true' in result.stderr and b'"stopped":true' in result.stdout
            else:
                assert b'"ready":true' not in result.stderr
                assert b"remote source admission refused" in result.stderr

        # A valid inherited value for a missing slot still grants no access.
        env.update(values)
        missing = dict(values)
        del missing["MATRIX_CHAT_TOKEN"]
        serve("deny", 1, missing)
        for key in values:
            invalid = "0:synthetic-invalid" if key == "TELEGRAM_CHAT_TOKEN" else "invalid token"
            serve("deny", 1, dict(values, **{key: invalid}))
        for key in values:
            del env[key]
        assert peer.connections == 0 and peer.requests == []
        assert not (events / "sources.v1").exists()
        assert not (events / "receipts.jsonl").exists()

        serve("serve", 0, values)
        with peer.lock:
            requests = list(peer.requests)
        assert len(requests) >= 8, requests
        for authorization, steps in plans.values():
            path = urlsplit(steps[0][0]).path
            matching = [r for r in requests if urlsplit(r["path"]).path == path]
            assert [r["path"] for r in matching[:2]] == [steps[0][0], steps[1][0]], matching
            assert all(r["path"] == steps[2][0] for r in matching[2:]), matching
            for request in matching:
                headers = [v for k, v in request["headers"] if k.lower() == "authorization"]
                assert headers == ([authorization] if authorization else [])
                assert request["method"] == "GET" and request["body"] == b""
        assert all(r["path"] in responses for r in requests), requests

    rows = [json.loads(line) for line in (events / "receipts.jsonl").read_bytes().splitlines()]
    assert len(rows) == 4, rows
    by_source = {r["envelope"]["source_id"]: r for r in rows}
    expected = {
        "telegram": ("telegram:2", "13"), "discord": ("discord:21", "21"),
        "slack": ("slack:30.000002", "30.000002"), "matrix": ("matrix:$fresh", "s/2"),
    }
    for source, (event_id, position) in expected.items():
        receipt = by_source[source]
        assert receipt["event_id"] == event_id and receipt["outcome"]["kind"] == "dispatched", receipt
        assert state(events, source)["position"] == {"batch": 2, "token": position}
    for path in [events / "receipts.jsonl", *(events / "sources.v1").iterdir()]:
        if path.is_file():
            stored = path.read_bytes()
            for secret in values.values():
                assert secret.encode() not in stored, path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--noko", type=Path, required=True)
    parser.add_argument("--test", type=Path, required=True)
    parser.add_argument("--scratch", type=Path, required=True, help="existing private resolved scratch directory")
    args = parser.parse_args()
    assert __debug__
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=args.scratch.resolve(strict=True), prefix="chat-inputs-") as scratch:
        exercise(args.noko.resolve(strict=True), args.test.resolve(strict=True), Path(scratch))
    print("Darwin events serve armed four chat readers, retired four pages and refused invalid credentials before dial")


if __name__ == "__main__":
    main()
