"""Independent signed fixtures, local-only checks and durable event uniqueness."""

import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import hmac
import json
import sys

from peer import API_KEY, NOW, Response, approve, compact, email, fixture, writer_args, writer_policy


def secret(raw):
    return "whsec_" + base64.b64encode(raw).decode("ascii")


def signed_headers(raw_key, prefix, event, timestamp, body):
    digest = hmac.new(raw_key, f"{event}.{timestamp}.".encode() + body, hashlib.sha256).digest()
    signature = base64.b64encode(digest).decode("ascii")
    return {f"{prefix}-id": event, f"{prefix}-timestamp": str(timestamp),
            f"{prefix}-signature": "v1,YmFk v2,unused v1," + signature}


def exercise(case):
    key = b"private independent webhook fixture"
    policy = case.policy("hooks", "verifier", {"endpoint": "endpoint-a", "writer_account": "writer"},
                         {"webhooks.verify": {"bytes": 8 * 1024 * 1024}})
    for invalid in ("whsec_!!!!", "whsec_QUJD!!!!", "whsec_", "whsec_QQ", "whsec_QR==", API_KEY,
                    "whsec_" + "QUJD" * 4095):
        assert case.login(policy, invalid, code=3) == b""
        assert not (case.app / "credentials").exists()
    case.login(policy, secret(key))
    # The next fresh event must still verify with the original key.
    assert case.login(policy, "whsec_QUJD!!!!", code=3) == b""

    writer = writer_policy(case)
    case.login(writer, API_KEY)
    case.api.reply = lambda req: Response.json({"id": "hook-mail-id"})
    args = writer_args(case, "emails.send", email())
    confirmation = approve(case, "emails.send", args)
    assert json.loads(case.operation("emails.send", "writer", *args, *confirmation))["ids"] == ["hook-mail-id"]
    assert len(case.api.requests()) == 1

    body = compact({"type": "email.delivered", "account": "tenant-a", "endpoint": "endpoint-a",
                    "data": {"email_id": "hook-mail-id", "to": ["never-publish@example.com"]}})

    def verify(event, prefix="svix", *, timestamp=NOW, content=body, signature_body=None,
               edit_headers=None, code=0, leaf=None, signing_key=None, alias="hooks", env=None):
        headers = signed_headers(key if signing_key is None else signing_key, prefix, event, timestamp,
                                 content if signature_body is None else signature_body)
        if edit_headers:
            headers = edit_headers(headers)
        location = event if leaf is None else leaf
        headers_file = case.file(location + ".headers", headers)
        body_file = case.file(location + ".body", content)
        output = case.operation("webhooks.verify", alias, "--headers", headers_file,
                                "--headers-grant", headers_file, "--body", body_file, "--body-grant", body_file,
                                code=code, env=env)
        assert b"never-publish" not in output and b"whsec_" not in output
        return json.loads(output) if output else None

    assert verify("writer-role", alias="writer", code=3) is None
    denied_headers = case.file("grant.headers", signed_headers(key, "svix", "grant", NOW, body))
    denied_body = case.file("grant.body", body)
    common = ("--headers", denied_headers, "--headers-grant", denied_headers, "--body", denied_body)
    assert case.command("webhooks.verify", "--account", "hooks", "--grant", "emails.send",
                        *common, "--body-grant", denied_body, code=2) == b""
    assert case.operation("webhooks.verify", "hooks", *common, "--body-grant", denied_headers, code=2) == b""
    assert not list((case.app / "resend-v1").glob("event-*"))

    for prefix, event, skew in (("svix", "old-boundary", -300), ("webhook", "future-boundary", 300)):
        outcome = verify(event, prefix, timestamp=NOW + skew)
        assert outcome == {"event_type": "email.delivered", "event_id": event, "message_id": "hook-mail-id"}
    for skew in (-301, 301):
        assert verify("expired-" + str(skew), timestamp=NOW + skew, code=3) is None
    assert verify("overflow", timestamp=2**63, code=3) is None
    assert verify("whitespace", content=body + b"\n", signature_body=body, code=3) is None
    assert verify("wrong-account", content=body.replace(b"tenant-a", b"tenant-b"), code=3) is None
    assert verify("wrong-endpoint", content=body.replace(b"endpoint-a", b"endpoint-b"), code=3) is None
    assert verify("unknown-message", content=body.replace(b"hook-mail-id", b"other-id"), code=3) is None
    assert verify("mixed-prefix", edit_headers=lambda h: h | {"webhook-id": "mixed-prefix"}, code=3) is None
    assert verify("case-dupe", edit_headers=lambda h: h | {"Svix-ID": "case-dupe"}, code=3) is None
    assert verify("exact-dupe", edit_headers=lambda h: b'{"svix-id":"duplicate",' + compact(h)[1:], code=3) is None
    assert verify("incomplete", edit_headers=lambda h: {k: v for k, v in h.items() if k != "svix-timestamp"},
                  code=3) is None
    assert verify("header-cap", edit_headers=lambda h: h | {"padding": "x" * (65536 + 1)}, code=3) is None

    def field_lines(headers):
        return b"".join(f"{name}: {value}\r\n".encode() for name, value in headers.items())

    assert verify("field-lines", edit_headers=field_lines)["event_id"] == "field-lines"
    with ThreadPoolExecutor(2) as pool:
        race = list(pool.map(lambda i: verify("race", leaf=f"race-{i}", code=(0, 3)), range(2)))
    assert {"replay" if r.get("state") == "replay" else r["event_id"] for r in race} == {"race", "replay"}
    assert verify("race", "webhook", code=3) == {"state": "replay"}
    assert verify("race", content=body + b"\n", code=3) == {"state": "replay"}
    assert len(list((case.app / "resend-v1").glob("event-*"))) == 4

    rotated = b"a separate rotated fixture secret"
    case.login(policy, secret(rotated))
    assert verify("old-boundary", "webhook", signing_key=rotated, code=3) == {"state": "replay"}
    assert verify("wrong-signing-key", code=3) is None
    assert verify("rotated-event", signing_key=rotated)["event_id"] == "rotated-event"
    case.login(policy | {"account": "hooks-alt"}, secret(rotated))
    assert verify("rotated-event", signing_key=rotated, alias="hooks-alt", code=3) == {"state": "replay"}
    directory = case.app / "resend-v1"
    directory.chmod(0o500)
    try:
        assert verify("unsafe-store", signing_key=rotated, code=3) is None
    finally:
        directory.chmod(0o700)
    assert verify("unsafe-store", signing_key=rotated)["event_id"] == "unsafe-store"
    assert verify("dir-sync", signing_key=rotated, code=4,
                  env={"NOKO_RESEND_FIXTURE_FAIL_SYNC": "event"}) is None
    assert verify("dir-sync", signing_key=rotated, code=3) == {"state": "replay"}
    assert [req.method for req in case.api.requests()] == ["POST"]
    assert not case.sink.requests()


if __name__ == "__main__":
    with fixture(sys.argv[1]) as active:
        exercise(active)
