"""Paid confirmation, exact writer requests and crash evidence through CLI."""

from concurrent.futures import ThreadPoolExecutor
import datetime
import json
import sys
import subprocess
import threading

from peer import API_KEY, NOW, Response, approve, compact, email, fixture, writer_args, writer_policy


def exercise(case):
    policy = writer_policy(case)
    case.login(policy, API_KEY)
    reply = ["normal"]
    previous_schedule = ["2027-01-15T08:01:00Z"]

    def api(req):
        if req.target == "/emails/sent-id" and req.method == "GET":
            return Response.json({"id": "sent-id", "last_event": "delivered"})
        if req.target == "/emails/scheduled-id" and req.method == "GET":
            return Response.json({"id": "scheduled-id", "last_event": "scheduled",
                                  "scheduled_at": previous_schedule[0]})
        if req.target == "/emails/scheduled-id" and req.method == "PATCH":
            return Response.json({"id": "scheduled-id", "providerField": {"Unchanged": 7}})
        if req.method != "POST" or req.target not in ("/emails", "/emails/batch"):
            return Response.json({}, 404)
        if reply[0] == "drop":
            return Response(drop=True)
        if reply[0] == "reject":
            return Response.json({"secret": API_KEY}, 403)
        if reply[0] == "partial-http":
            return Response.json({"id": "unconfirmed"}, 206)
        if req.target == "/emails":
            return Response.json({"id": "sent-id", "Echo": "fixture%2Fkey-CANARY",
                                  "New": {"Mixed-Case": [True, 9, "known-safe"]}}, 202)
        if reply[0] == "partial":
            return Response.json({"data": [{"id": "observed-first"}]})
        if reply[0] == "ambiguous":
            return Response.json({"data": [{"id": "repeated"}, {"id": "repeated"}]})
        count = len(json.loads(req.body))
        return Response.json({"data": [{"id": f"batch-{i}", "providerField": i} for i in range(count)]})

    case.api.reply = api
    body = compact(email() | {"headers": {"X-Mixed-Case": "fixture"},
                              "variables": {"MiXeD": {"nested": [1, True, None]}},
                              "future": {"KnownCase": ["a", {"new": "field"}]}})
    args = writer_args(case, "emails.send", body, "--idempotency-key", "send-key")
    case.operation("emails.send", "writer", *args[:4], "--plan", code=2)
    apply = approve(case, "emails.send", args)
    assert not case.all_requests()
    denied = (*apply[:3], "0" * 64)
    case.operation("emails.send", "writer", *args, *denied, code=3)
    assert not case.all_requests()
    result = json.loads(case.operation("emails.send", "writer", *args, *apply))
    assert result["state"] == "accepted_pending" and result["ids"] == ["sent-id"]
    assert result["data"]["New"] == {"Mixed-Case": [True, 9, "known-safe"]}
    assert result["data"]["Echo"] is None
    request = case.api.requests()[-1]
    assert (request.method, request.target, request.key, request.body, request.bearer) == (
        "POST", "/emails", "send-key", body, "Bearer " + API_KEY,
    )

    status = json.loads(case.operation("emails.send", "writer", "--status", apply[1]))
    assert status["state"] == "accepted_pending" and status["ids"] == ["sent-id"]
    reader = case.policy("reader", "reader", {"sent": ["sent-id", "scheduled-id"]}, {"emails.get": {"bytes": 8192}})
    case.login(reader, "read-fixture")
    checked = json.loads(case.operation("emails.send", "writer", "--status", apply[1],
                                        "--read-account", "reader", "--read-grant", "emails.get"))
    assert checked["reconciliation"] == "checked" and checked["last_events"] == ["delivered"]
    assert case.api.requests()[-1].target == "/emails/sent-id" and case.api.requests()[-1].bearer == "Bearer read-fixture"

    different = writer_args(case, "emails.send", email() | {"subject": "different"}, "--idempotency-key", "send-key")
    conflict = approve(case, "emails.send", different)
    count = len(case.all_requests())
    result = json.loads(case.operation("emails.send", "writer", *different, *conflict, code=1))
    assert result["state"] == "pre_send_failure" and len(case.all_requests()) == count

    batch = [email(["also@example.com", "to@example.com"]) | {"unknown": {"MiXeD": [{}, 23]}},
             email(["to@example.com", "also@example.com"]) | {"headers": {"X-Any-Case": "yes"}}]
    raw = json.dumps(batch, indent=2).encode() + b"\n"
    args = writer_args(case, "emails.batch", raw)
    apply = approve(case, "emails.batch", args)
    done = json.loads(case.operation("emails.batch", "writer", *args, *apply))
    assert done["ids"] == ["batch-0", "batch-1"] and done["state"] == "confirmed"
    assert [row["providerField"] for row in done["data"]["data"]] == [0, 1]
    assert case.api.requests()[-1].body == raw and case.api.requests()[-1].target == "/emails/batch"

    scheduled = datetime.datetime.fromtimestamp(NOW + 120, datetime.timezone.utc).isoformat()
    args = writer_args(case, "emails.update", {"scheduled_at": scheduled})
    apply = approve(case, "emails.update", args)
    assert json.loads(case.operation("emails.update", "writer", *args, *apply))["ids"] == ["scheduled-id"]
    assert case.api.requests()[-1].method == "PATCH" and case.api.requests()[-1].target == "/emails/scheduled-id"
    assert json.loads(case.api.requests()[-1].body) == {"scheduled_at": scheduled}
    assert [req.method for req in case.api.requests()[-3:]] == ["GET", "GET", "PATCH"]
    assert all(req.bearer == "Bearer read-fixture" for req in case.api.requests()[-3:-1])
    count = len(case.all_requests())
    repeated = json.loads(case.operation("emails.update", "writer", *args, *apply, code=4))
    assert repeated["state"] == "outcome_unknown" and len(case.all_requests()) == count
    assert json.loads(case.operation("emails.update", "writer", "--status", apply[1]))["ids"] == ["scheduled-id"]
    stale = approve(case, "emails.update", args)
    previous_schedule[0] = "2027-01-15T08:03:00Z"
    case.operation("emails.update", "writer", *args, *stale, code=3)
    assert case.api.requests()[-1].method == "GET"

    count = len(case.all_requests())
    for invalid in (
        batch + [email() | {"to": [""]}],
        [email() for _ in range(101)],
        [email(["to@example.com"] * 51)],
        [email() | {"bcc": "to@example.com\r\nforged"}],
        [email() | {"reply_to": "a" * 255}],
        [email() | {"headers": {"X-Header": "bad\nvalue"}}],
        [email() | {"from": "different@example.com"}],
        [email() | {"attachments": [{"filename": "secret", "path": "https://other.test/"}]}],
        [email() | {"attachments": [{"filename": "bad.txt", "content": "!!!!"}]}],
        [email() | {"scheduled_at": "2027-01-15T09:02:00+00:60"}],
        [email() | {"scheduled_at": "2027-01-15T08:02:00.000"}],
        b'[{"from":"from@example.com","from":"from@example.com","to":"to@example.com","subject":"s","text":"x"}]',
        b'[{"from":"from@example.com","to":"to@example.com","subject":"s","text":"x","overflow":9223372036854775808}]',
    ):
        bad = writer_args(case, "emails.batch", invalid)
        case.operation("emails.batch", "writer", *bad, "--plan", code=3)
    bad = writer_args(case, "emails.update", {"id": "scheduled-id"})
    case.operation("emails.update", "writer", *bad, "--plan", code=3)
    assert len(case.all_requests()) == count

    large = writer_args(case, "emails.batch", [email(["to@example.com"] * 50)] + [email()] * 99)
    large_apply = approve(case, "emails.batch", large)
    assert len(json.loads(case.operation("emails.batch", "writer", *large, *large_apply))["ids"]) == 100

    scheduled_body = compact(email() | {"scheduled_at": scheduled,
                                      "attachments": [{"filename": "fixture.txt", "content": "Zg=="}]})
    args = writer_args(case, "emails.send", scheduled_body)
    apply = approve(case, "emails.send", args)
    assert json.loads(case.operation("emails.send", "writer", *args, *apply))["ids"] == ["sent-id"]
    assert case.api.requests()[-1].body == scheduled_body

    for variant, expected_state, code in (
        ("reject", "auth_rejected", 1),
        ("partial-http", "outcome_unknown", 4),
    ):
        reply[0] = variant
        apply = approve(case, "emails.send", args)
        count = len(case.api.requests())
        result = json.loads(case.operation("emails.send", "writer", *args, *apply, code=code))
        assert result["state"] == expected_state and result["ids"] == []
        assert json.loads(case.operation("emails.send", "writer", "--status", apply[1], code=code)) == result
        assert len(case.api.requests()) == count + 1

    for variant, expected_ids in (("partial", ["observed-first", ""]), ("ambiguous", ["", ""])):
        reply[0] = variant
        args = writer_args(case, "emails.batch", batch)
        apply = approve(case, "emails.batch", args)
        uncertain = json.loads(case.operation("emails.batch", "writer", *args, *apply, code=4))
        assert uncertain["state"] == "outcome_unknown" and uncertain["ids"] == expected_ids
        restart = json.loads(case.operation("emails.batch", "writer", "--status", apply[1], code=4))
        assert restart == uncertain
    reply[0] = "drop"
    args = writer_args(case, "emails.send", email())
    apply = approve(case, "emails.send", args)
    count = len(case.api.requests())
    assert json.loads(case.operation("emails.send", "writer", *args, *apply, code=4))["state"] == "outcome_unknown"
    assert len(case.api.requests()) == count + 1
    case.operation("emails.send", "writer", "--status", apply[1], code=4)
    case.operation("emails.send", "writer", *args, *apply, code=4)
    assert len(case.api.requests()) == count + 1

    keyed = writer_args(case, "emails.send", email(), "--idempotency-key", "lost-key")
    lost = approve(case, "emails.send", keyed)
    count = len(case.api.requests())
    case.operation("emails.send", "writer", *keyed, *lost, code=4)
    assert len(case.api.requests()) == count + 1
    assert case.api.requests()[-1].key == "lost-key"
    fresh = approve(case, "emails.send", keyed)
    refused = json.loads(case.operation("emails.send", "writer", *keyed, *fresh, code=1))
    assert refused["state"] == "pre_send_failure"
    assert json.loads(case.operation("emails.send", "writer", "--status", lost[1], code=4))["state"] == "outcome_unknown"
    assert len(case.api.requests()) == count + 1

    unsynced = approve(case, "emails.send", args)
    count = len(case.api.requests())
    case.operation("emails.send", "writer", *args, *unsynced, code=4,
                   env={"NOKO_RESEND_FIXTURE_FAIL_SYNC": "claim"})
    case.operation("emails.send", "writer", "--status", unsynced[1], code=4)
    case.operation("emails.send", "writer", *args, *unsynced, code=4)
    assert len(case.api.requests()) == count

    got_request = threading.Event()
    release = threading.Event()

    def stalled(req):
        got_request.set()
        release.wait(timeout=10)
        return Response(drop=True)

    case.api.reply = stalled
    cancelled = approve(case, "emails.send", args)
    count = len(case.api.requests())
    command = [case.exe, "connector", "resend", "emails.send", "--account", "writer", "--grant",
               "emails.send", *map(str, args), *cancelled]
    with subprocess.Popen(command, cwd=case.home, env=case.env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            assert got_request.wait(timeout=10)
            child.terminate()
        finally:
            release.set()
            if child.poll() is None and not got_request.is_set():
                child.kill()
        try:
            stdout, stderr = child.communicate(timeout=15)
        except subprocess.TimeoutExpired:
            child.kill()
            child.communicate()
            raise
        assert child.returncode == 4 and b"outcome_unknown" in stdout
        assert API_KEY.encode() not in stdout + stderr
    case.operation("emails.send", "writer", "--status", cancelled[1], code=4)
    assert len(case.api.requests()) == count + 1

    case.api.reply = api
    reply[0] = "normal"
    apply = approve(case, "emails.send", args)
    count = len(case.api.requests())
    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(lambda _: json.loads(case.operation(
            "emails.send", "writer", *args, *apply, code=(0, 4)))["state"], range(2)))
    assert sorted(results) == ["accepted_pending", "outcome_unknown"]
    assert len(case.api.requests()) == count + 1

    receipt = case.app / "resend-v1" / ("receipt-" + apply[1])
    data = receipt.read_bytes()
    receipt.write_bytes(bytes((data[0] ^ 1,)) + data[1:])
    assert json.loads(case.operation("emails.send", "writer", "--status", apply[1], code=4))["state"] == "outcome_unknown"
    apply = approve(case, "emails.send", args)
    count = len(case.api.requests())
    for clock in (NOW - 1, NOW + 300):
        case.operation("emails.send", "writer", *args, *apply, code=3,
                       env={"NOKO_RESEND_FIXTURE_NOW": str(clock)})
    case.login(policy, "rotated-fixture")
    case.operation("emails.send", "writer", *args, *apply, code=3)
    assert len(case.api.requests()) == count
    for record in (case.app / "resend-v1").iterdir():
        assert all(value not in record.read_bytes() for value in (b"Fixture body", API_KEY.encode(), b"to@example.com"))


if __name__ == "__main__":
    with fixture(sys.argv[1]) as active:
        exercise(active)
