"""Exercise the native connector entry points through the shared HTTPS transport."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from pki import Pki
from server import Server, reply

NOW = 1_700_000_000
HOST = "api.fixture.test"
TOKEN = "synthetic-chat-token"
BOT = "123:synthetic-key"


def response(body, status=200, **kwargs):
    return reply(status, json.dumps(body, separators=(",", ":")).encode(), **kwargs)


def fetch(prior="", **extras):
    return dict(action="fetch", prior=prior, batch=int(bool(prior)), **extras)


def send(channel, message, text="A synthetic reply", **extras):
    return dict(action="reply", channel=channel, message=message, text=text, **extras)


def kinds(output, *expected):
    assert [row["kind"] for row in output] == list(expected), output


def events(row):
    return [(json.loads(item["envelope"]), item["route"]) for item in (row["events"] or [])]


def params(request):
    return {key: values[0] for key, values in parse_qs(urlsplit(request["path"]).query).items()}


def paths(requests):
    return [urlsplit(request["path"]).path for request in requests]


def check_post(request, path, body):
    assert request["method"] == "POST", request
    assert request["path"] == path, request
    assert json.loads(request["body"]) == body, request
    headers = {name.lower(): value for name, value in request["headers"]}
    assert headers["content-type"] == "application/json", headers
    assert "idempotency-key" not in headers, headers


def telegram_update(update, channel, message, text, entities=()):
    return {
        "update_id": update,
        "message": {
            "chat": {"id": channel}, "message_id": message, "text": text,
            "from": {"id": 9, "is_bot": True}, "entities": entities,
        },
    }


def telegram_updates(*rows):
    return response({"ok": True, "result": rows})


def telegram(run):
    offset = "11"
    text = "😀 @alice"
    spans = [
        {"type": "mention", "offset": 3, "length": 6},
        {"type": "mention", "offset": 1, "length": 1},
        {"type": "text_mention", "user": {"id": 42}},
    ]
    updates = telegram_updates(
        {"update_id": 15, "edited_message": {}},
        telegram_update(14, -7, 5, "other granted chat"),
        telegram_update(12, -99, 1, "outside grant"),
        telegram_update(11, -6, 5, text, spans),
        telegram_update(10, -6, 4, "stale"),
    )
    output, req, auth = run(
        "telegram", ["-6", "-7"],
        [fetch(), fetch(offset), {"action": "reopen"}, fetch("16"), send("-6", "5"),
         send("-7", "5"), send("-6", "5"), send("-99", "5"), fetch("16", cancel=True)],
        [telegram_updates({"update_id": 10}), updates,
         telegram_updates(telegram_update(14, -7, 5, "other granted chat")),
         response({"ok": True}), response({"ok": False}), response({"ok": True}, cut_after=3)],
    )
    kinds(output, "Page", "Page", "Idle", "Confirmed", "Rejected", "Unknown", "Rejected", "Unknown")
    assert output[0]["token"] == offset and not events(output[0])
    assert output[1]["token"] == "16"
    first, second = events(output[1])
    assert first[1] == {"channel": "-6", "message_id": "5"}
    assert second[1] == {"channel": "-7", "message_id": "5"}
    assert first[0]["payload"] == {
        "author_id": "9", "author_is_bot": True, "channel": "-6", "mentions": ["@alice", "42"],
        "message_id": "5", "platform": "telegram", "text": text,
    }
    for row, channel in ((first, "-6"), (second, "-7")):
        framed = b"".join(len(part).to_bytes(8, "big") + part for part in (channel.encode(), b"5"))
        assert row[0]["event_id"] == "src:" + hashlib.sha256(framed).hexdigest(), row
    assert paths(req) == [f"/bot{BOT}/getUpdates"] * 3 + [f"/bot{BOT}/sendMessage"] * 3
    assert auth == [[]] * 6
    assert [params(r) for r in req[:3]] == [
        {"offset": "-1", "limit": "1", "timeout": "0"},
        {"offset": offset, "limit": "100", "timeout": "25"},
        {"offset": "16", "limit": "100", "timeout": "25"},
    ]
    check_post(req[3], f"/bot{BOT}/sendMessage", {
        "chat_id": "-6", "reply_to_message_id": 5, "text": "A synthetic reply",
    })
    output, req, _ = run("telegram", ["7"], [fetch(), fetch("0"), fetch("0"), fetch("bad")],
                         [telegram_updates(), telegram_updates({"update_id": 2**64 - 1}),
                          telegram_updates({"update_id": 5}, {"update_id": 5})])
    kinds(output, "Page", "Invalid", "Invalid", "Invalid")
    assert output[0]["token"] == "0" and len(req) == 3
    output, req, _ = run("telegram", ["7"], [fetch("0"), fetch(str(2**64 - 1))], [
        telegram_updates(telegram_update(2**64 - 2, 7, 5, "at the numeric boundary")),
        telegram_updates({"update_id": 2**64 - 1}),
    ])
    kinds(output, "Page", "Invalid")
    assert output[0]["token"] == str(2**64 - 1)
    assert events(output[0])[0][0]["event_id"] == "src:5"
    assert params(req[1])["offset"] == str(2**64 - 1)
    for token in ["0:key", "12:two:keys", "12:bad/key", "18446744073709551616:key"]:
        output, req, _ = run("telegram", ["7"], [fetch()], [], token=token)
        assert output == [] and req == []


def discord_message(ident, user="10", bot=False, mentions=("88",), channel="5"):
    return {"id": str(ident), "channel_id": channel, "author": {"id": user, "bot": bot},
            "content": f"message {ident}", "mentions": [{"id": value} for value in mentions]}


def discord(run):
    output, req, auth = run(
        "discord", ["5"], [fetch(), fetch("0"), fetch("8"), send("5", "4"), send("5", "4"),
                            send("5", "4"), send("5", "4", "a" * 2001)],
        [response([]),
         response([discord_message(8, mentions=()), discord_message(7, bot=True),
                   discord_message(6, user="88"), discord_message(4), discord_message(2)]),
         response([discord_message(9, channel="6")]), reply(204), reply(403), reply(502)],
        channel="5", bot="88", ignore_bots=True, ignore_self=True, require_mention=True,
        endpoint=f"https://{HOST}/api/v10",
    )
    kinds(output, "Page", "Page", "Invalid", "Confirmed", "Rejected", "Unknown", "Rejected")
    assert output[0]["token"] == "0" and not events(output[0])
    assert output[1]["token"] == "8"
    assert [e[0]["event_id"] for e in events(output[1])] == ["src:2", "src:4"]
    assert paths(req) == ["/api/v10/channels/5/messages"] * 6
    assert [params(r) for r in req[:3]] == [
        {"limit": "1"}, {"after": "0", "limit": "100"}, {"after": "8", "limit": "100"},
    ]
    assert auth == [[f"Bot {TOKEN}"]] * 6
    check_post(req[3], "/api/v10/channels/5/messages", {
        "content": "A synthetic reply", "message_reference": {"message_id": "4"},
    })
    output, req, _ = run("discord", ["5"], [fetch()], [], channel="5", require_mention=True)
    assert output == [] and req == []


def slack_entry(stamp, **fields):
    return {"ts": stamp, "user": "U1", "text": "Hi <@U2|label> and <@U3>", **fields}


def slack_history(entries=(), cursor="", more=False):
    return response({"ok": True, "messages": entries, "has_more": more,
                     "response_metadata": {"next_cursor": cursor}})


def slack(run):
    baseline = f"{NOW}.000000"
    first, second = slack_entry(f"{NOW}.01"), slack_entry(f"{NOW}.0010", bot_id="B1")
    ignored = {"ts": f"{NOW}.9", "subtype": "channel_join"}
    output, req, auth = run(
        "slack", ["C1"],
        [fetch(), fetch(baseline), fetch(baseline), fetch(baseline), fetch(baseline),
         send("C1", second["ts"]), send("C1", second["ts"]), send("C1", second["ts"])],
        [slack_history(), slack_history([first], "a+ /=", True),
         reply(429, headers=[("Retry-After", "1000")]), reply(503), slack_history([first, second, ignored]),
         response({"ok": True}), response({"ok": False}), response({"ok": "true"})],
        channel="C1",
    )
    kinds(output, "Page", "Continue", "Continue", "Continue", "Page", "Confirmed", "Rejected", "Unknown")
    assert output[0]["token"] == baseline and not events(output[0])
    assert [r["delay_ms"] for r in output[1:4]] == [0, 60000, 200]
    assert output[4]["token"] == ignored["ts"]
    found = events(output[4])
    assert [row[1]["message_id"] for row in found] == [second["ts"], first["ts"]]
    assert found[0][0]["payload"]["author_is_bot"] and found[0][0]["payload"]["mentions"] == ["U2", "U3"]
    assert paths(req) == ["/conversations.history"] * 5 + ["/chat.postMessage"] * 3
    assert params(req[0]) == {"channel": "C1", "limit": "1", "inclusive": "false"}
    assert params(req[1]) == {"channel": "C1", "limit": "200", "inclusive": "false", "oldest": baseline}
    assert all("cursor=a%2B%20%2F%3D" in r["path"] for r in req[2:5])
    assert auth == [[f"Bearer {TOKEN}"]] * 8
    check_post(req[5], "/chat.postMessage", {"channel": "C1", "thread_ts": second["ts"], "text": "A synthetic reply"})

    rows = [slack_entry(f"1.{i:06}") for i in range(101, 0, -1)]
    rows.append({"ts": "1.100000"})
    output, req, _ = run("slack", ["C1"], [fetch("1.0"), fetch("1.000100")],
                         [slack_history(rows), slack_history(rows[:1] + rows[-1:])], channel="C1")
    kinds(output, "Page", "Page")
    assert len(events(output[0])) == 100 and output[0]["token"] == "1.000100"
    assert len(events(output[1])) == 1 and output[1]["token"] == "1.100000"
    assert params(req[1])["oldest"] == output[0]["token"]

    pages = [slack_history([slack_entry(f"1.{i:06}")], f"cursor-{i}", True) for i in range(17, 7, -1)]
    output, req, _ = run(
        "slack", ["C1"], [fetch("1.0")] * 13,
        pages + [slack_history([slack_entry("1.000003")], "probe", True), slack_history(),
                 slack_history([slack_entry("1.000003")])], channel="C1",
    )
    kinds(output, *(["Continue"] * 12), "Page")
    assert [params(r)["latest"] for r in req[-3:]] == ["1.000005", "1.000003", "1.000004"]
    assert all("cursor" not in params(r) for r in req[-3:])
    assert output[-1]["token"] == "1.000003" and len(events(output[-1])) == 1

    pages = [slack_history([slack_entry("1.000001")], f"cursor-{i}", True) for i in range(10)]
    output, req, _ = run("slack", ["C1"], [fetch("1.0")] * 11, pages + [slack_history()], channel="C1")
    kinds(output, *(["Continue"] * 10), "Invalid")
    assert params(req[-1])["latest"] == "1.000002" and output[-1]["token"] == ""

    output, req, _ = run(
        "slack", ["C1"],
        [fetch("1.0"), fetch("1.0"), fetch("1.0"), fetch("1.0"), fetch("1.0"),
         fetch("1.0"), fetch("1.0"), fetch("1.0", generation=2)],
        [slack_history(cursor="loop"), slack_history(cursor="loop"), slack_history(more=True),
         reply(502), reply(502), reply(502), slack_history(cursor="fresh"), slack_history()],
        channel="C1",
    )
    kinds(output, "Continue", "Invalid", "Invalid", "Continue", "Continue", "Transient", "Continue", "Idle")
    assert params(req[-1]) == params(req[0]) and "cursor" not in params(req[3])
    assert all(not item["token"] and not events(item) for item in output)

    # Large but valid provider pages may exceed the existing pending-record
    # limit together. No partial candidate may leak out of that failed poll.
    large = "x" * 1_000_000
    pages = []
    for start in range(1, 11, 3):
        rows = [{"ts": f"1.{i:06}", "user": "U1", "text": large} for i in range(start, min(start + 3, 11))]
        cursor = f"large-{start}" if start < 10 else ""
        pages.append(slack_history(rows, cursor, bool(cursor)))
    output, _, _ = run("slack", ["C1"], [fetch("1.0")] * len(pages), pages, channel="C1")
    kinds(output, "Continue", "Continue", "Continue", "Invalid")
    assert all(not item["token"] and not events(item) for item in output)


def matrix_page(token, joined):
    return response({"next_batch": token, "rooms": {"join": joined}})


def timeline(*rows, **fields):
    return {"timeline": {"events": rows, **fields}}


def matrix(run):
    a, b, other = "!a:fixture", "!b:fixture", "!other:fixture"
    output, req, auth = run(
        "matrix", [a, b],
        [fetch(), fetch("s+ /=a"), {"action": "reopen"}, fetch("next"), fetch("next"), fetch("next"),
         fetch("corrupt\u0000token"), send("not-a-room", "id")],
        [matrix_page("s+ /=a", {a: timeline({"event_id": "$historic"}, limited=True)}),
         matrix_page("next", {b: timeline({"event_id": "$b"}), other: timeline({"event_id": "$outside"}),
                              a: timeline({"event_id": "$a"}, {"type": "m.room.message", "content": {"body": "event"}})}),
         matrix_page("gap", {a: timeline({"event_id": "$gap"}, limited=True)}),
         matrix_page("wrong", {a: timeline({"event_id": "$bad", "room_id": other})}),
         reply(body=b" " * (1024 * 1024 + 1))],
    )
    kinds(output, "Page", "Page", "Invalid", "Invalid", "Invalid", "Invalid", "Rejected")
    assert output[0]["token"] == "s+ /=a" and not events(output[0])
    found = events(output[1])
    assert [row[0]["payload"]["room_id"] for row in found] == [a, a, b]
    assert [row[0]["payload"]["since"] for row in found] == ["next"] * 3
    assert all(not row[1]["channel"] and not row[1]["message_id"] for row in found)
    framed = b"".join(len(part).to_bytes(8, "big") + part for part in (b"next", a.encode(), b"1"))
    assert [row[0]["event_id"] for row in found] == [
        "src:$a", "src:missing:" + hashlib.sha256(framed).hexdigest(), "src:$b",
    ]
    assert paths(req) == ["/_matrix/client/v3/sync"] * 5
    assert params(req[0]) == {"timeout": "30000"}
    assert req[1]["path"].endswith("since=s%2B%20%2F%3Da")
    assert all(params(r)["since"] == "next" for r in req[2:])
    assert auth == [[f"Bearer {TOKEN}"]] * 5


def denial(run):
    for endpoint in [f"http://{HOST}", f"https://user@{HOST}", f"https://{HOST}/x//y",
                     f"https://{HOST}/%2e%2e", f"https://{HOST}/a/../b", f"https://{HOST}?q=1",
                     f"https://{HOST}/a#fragment", f"https://{HOST}:444", "https://127.0.0.1"]:
        output, req, _ = run("slack", ["C1"], [fetch()], [], endpoint=endpoint, channel="C1")
        assert output == [] and req == []
    output, req, _ = run(
        "slack", ["C1"], [fetch(), fetch(), fetch()],
        [reply(302, headers=[("Location", "/redirect")]), response({"ok": False, "error": "invalid_auth"}),
         reply(401)], channel="C1",
    )
    kinds(output, "Invalid", "Denied", "Denied")
    assert paths(req) == ["/conversations.history"] * 3
    output, req, _ = run(
        "slack", ["C1"], [send("C1", "1.001", cancel_on_dial=True)], [], channel="C1",
        unread_connections=1,
    )
    assert output[0]["kind"] in {"Rejected", "Unknown"} and not req
    output, req, _ = run("slack", ["C1"], [fetch()], [], channel="C1", leaf="wrong_san",
                         unread_connections=1)
    kinds(output, "Invalid")
    assert not req


def main():
    driver, directory = (Path(arg).resolve() for arg in sys.argv[1:])
    directory.mkdir(mode=0o700)
    pki = Pki.generate(directory)
    home = directory / "home"
    home.mkdir(mode=0o700)
    serial = 0

    def run(adapter, channels, steps, answers, *, unread_connections=0, leaf="good", **options):
        nonlocal serial
        serial += 1
        cert, key = pki.leaves[leaf]
        with Server(cert, key, answers or [reply(500)]) as server:
            fixture = {
                "adapter": adapter, "channels": channels, "steps": steps, "port": server.port,
                "ca": str(pki.ca_pem), "token": BOT if adapter == "telegram" else TOKEN, **options,
            }
            path = directory / f"case-{serial}.json"
            with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as file:
                json.dump(fixture, file)
            # subprocess.run drains stdout and stderr concurrently and reaps on timeout.
            child = subprocess.run([str(driver), str(path)], capture_output=True, text=True,
                                   timeout=25, env={"HOME": str(home), "PATH": "/usr/bin:/bin"})
            assert child.returncode == 0 and not child.stderr, (serial, child.returncode, child.stderr)
            assert fixture["token"] not in child.stdout, serial
            output = [] if child.stdout.strip() == "refused" else [json.loads(line) for line in child.stdout.splitlines()]
        assert 0 <= server.connections - len(server.requests) <= unread_connections, serial
        return output, server.requests, server.header_values("authorization")

    for case in (telegram, discord, slack, matrix, denial):
        case(run)
        print(f"{case.__name__}: passed")


if __name__ == "__main__":
    main()
