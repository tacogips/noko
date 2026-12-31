"""Resend reader and anonymous attachment acceptance through real CLI."""

import json
import sys

from peer import ALT_KEY, API_KEY, DOWNLOAD, Fixture, Response, fixture

SIGNED_TARGET = "/object/a%20b?X-Signature=SINK_SIGNATURE&part=a%2Fb&order=2"
FILE_BYTES = b"\x00\x01resend\x00\xff\r\n"
EXPIRY = "2027-01-15T08:10:00Z"


def exercise(case: Fixture):
    limits = {
        "domains.list": {"bytes": 8192, "items": 1, "pages": 3},
        "domains.get": {"bytes": 8192},
        "emails.get": {"bytes": 8192},
    }
    for source in ("emails", "receiving"):
        limits[source + ".attachments.get"] = {"bytes": 8192}
        limits[source + ".attachments.list"] = {"bytes": 8192, "items": 8, "pages": 2}
        limits[source + ".attachments.download"] = {"bytes": 8192}
    policy = case.policy(
        "reader", "reader",
        {"domains": ["one.example.com", "two.example.com"], "domain_ids": ["d-1", "d-2"],
         "sent": ["out/id"], "received": ["incoming"], "attachments": ["attach"]},
        limits, DOWNLOAD,
    )
    assert b"attachments.download" in case.command("--help")
    assert b"--read-grant" in case.command("receiving", "attachments", "download", "--help")
    assert not case.all_requests()
    case.login(policy | {"downloadOrigin": ""}, API_KEY, code=3)
    case.login(policy | {"downloadOrigin": DOWNLOAD + ":443"}, API_KEY, code=3)
    case.login(policy | {"downloadOrigin": "https://api.resend.com"}, API_KEY, code=3)
    case.login(policy, "", "--env-name", "RESEND_SELECTED", env={"RESEND_SELECTED": "selected-fixture"})
    dupe = [False]
    transient = [0]
    download_link = [DOWNLOAD + SIGNED_TARGET]
    expire = [EXPIRY]
    wrong_parent = [False]
    replaced = [False]
    replace_policy = [None]

    def api(req):
        if req.target.startswith("/domains?"):
            second = "after=d-1" in req.target
            domain = "d-2" if second and not dupe[0] else "d-1"
            name = "two.example.com" if domain == "d-2" else "one.example.com"
            return Response.json({"has_more": not second or dupe[0], "data": [
                {"id": domain, "name": name, "status": "verified"},
            ]})
        if req.target == "/domains/d-1":
            if transient[0] > 0:
                transient[0] -= 1
                return Response(status=503, headers=(("Retry-After", "0"),))
            fields = {"id": "d-1", "name": "one.example.com", "status": "verified"}
            if req.bearer == "Bearer " + API_KEY:
                fields |= {"echo": "fixture%2Fkey-CANARY", "issued": "%72e_encodedCANARY"}
            return Response.json(fields)
        if req.target == "/emails/out%2Fid":
            return Response.json({"id": "out/id", "last_event": "delivered"})
        for path, parent, direction in (("/emails/out%2Fid", "out/id", "sent"),
                                        ("/emails/receiving/incoming", "incoming", "received")):
            if req.target == path + "/attachments/attach":
                if replace_policy[0] is not None and not replaced[0]:
                    replaced[0] = True
                    case.login(replace_policy[0], API_KEY)
                return Response.json({"id": "attach", "email_id": "foreign" if wrong_parent[0] else parent,
                                      "direction": direction, "size": len(FILE_BYTES),
                                      "download_url": download_link[0], "expires_at": expire[0]})
        return Response.json({}, 404)

    case.api.reply = api
    case.sink.reply = lambda req: Response(FILE_BYTES)
    case.operation("domains.get", "reader", "--id", "d-1")
    assert case.api.requests()[-1].bearer == "Bearer selected-fixture"
    case.login(policy, API_KEY, "--env-name", "RESEND_SELECTED", env={"RESEND_SELECTED": ALT_KEY})
    case.login(policy, None, "--use-store", env={"RESEND_API_KEY": ""})
    assert json.loads(case.command("auth", "status", "--account", "reader"))["state"] == "active"
    root = json.loads(case.operation("domains.list", "reader", "--limit", 1))
    assert [row["id"] for row in root["data"]] == ["d-1", "d-2"]
    assert root["pages"] == 2 and all(row["status"] == "verified" for row in root["data"])
    assert [req.target for req in case.api.requests()[-2:]] == ["/domains?limit=1", "/domains?limit=1&after=d-1"]
    assert all(r.bearer == "Bearer " + API_KEY for r in case.api.requests()[-2:])
    transient[0] = 2
    retries = len(case.all_requests())
    result = json.loads(case.operation("domains.get", "reader", "--id", "d-1"))
    assert len(case.all_requests()) == retries + 3
    transient[0] = 4
    retries = len(case.all_requests())
    case.operation("domains.get", "reader", "--id", "d-1", code=1)
    assert len(case.all_requests()) == retries + 3
    transient[0] = 0
    assert result["id"] == "d-1" and result["echo"] is None and result["issued"] is None
    alias = case.command("emails", "get", "--account", "reader", "--grant", "emails.get", "--id", "out/id")
    assert json.loads(alias)["id"] == "out/id"
    count = len(case.all_requests())
    case.command("emails", "get", "--account", "reader", "--grant", "emails get", "--id", "out/id", code=2)
    case.operation("domains.list", "reader", "--limit", 2, code=(1, 3))
    case.operation("domains.list", "reader", "--before", "d-1", "--after", "d-2", code=2)
    assert len(case.all_requests()) == count
    dupe[0] = True
    assert not case.operation("domains.list", "reader", "--limit", 1, code=1)
    dupe[0] = False

    def download(source, parent, leaf, code=0, **opts):
        path = case.app / leaf
        outcome = case.operation(source + ".attachments.download", "reader", "--email-id", parent,
                                 "--attachment-id", "attach", "--read-grant", source + ".attachments.get",
                                 "--output", path, "--create-grant", path, code=code, **opts)
        return path, outcome

    for source, mail in (("emails", "out/id"), ("receiving", "incoming")):
        one = case.operation(source + ".attachments.get", "reader", "--email-id", mail, "--attachment-id", "attach")
        assert json.loads(one)["download_url"] is None
        path, outcome = download(source, mail, source + ".bin")
        assert json.loads(outcome) == {"bytes": len(FILE_BYTES)} and path.read_bytes() == FILE_BYTES
        assert path.stat().st_mode & 0o777 == 0o600
    assert [req.target for req in case.sink.requests()] == [SIGNED_TARGET, SIGNED_TARGET]
    assert all("SINK_SIGNATURE" not in req.target for req in case.api.requests())

    for link in (DOWNLOAD + ".evil.test" + SIGNED_TARGET, DOWNLOAD + ":444" + SIGNED_TARGET,
                 DOWNLOAD + "/a%2F../b", DOWNLOAD + "/%0a", "https://download.resend.test@foreign.test/file"):
        before = len(case.sink.requests())
        download_link[0] = link
        path, _ = download("emails", "out/id", "refused.bin", 3)
        assert not path.exists() and len(case.sink.requests()) == before
    download_link[0] = DOWNLOAD + SIGNED_TARGET
    expire[0] = "2027-01-15T07:59:59Z"
    path, _ = download("emails", "out/id", "expired.bin", 1)
    assert not path.exists() and len(case.sink.requests()) == before
    expire[0] = EXPIRY
    wrong_parent[0] = True
    path, _ = download("receiving", "incoming", "wrong-parent.bin", 1)
    assert not path.exists() and len(case.sink.requests()) == before
    wrong_parent[0] = False
    path, _ = download("emails", "out/id", "private.bin", 1,
                       env={"NOKO_RESEND_FIXTURE_DOWNLOAD_PORT": ""})
    assert not path.exists() and len(case.sink.requests()) == before

    case.sink.reply = lambda req: Response(status=302, headers=(("Location", DOWNLOAD + "/other"),))
    path, _ = download("emails", "out/id", "redirect.bin", 1)
    assert not path.exists() and len(case.sink.requests()) == before + 1
    case.sink.reply = lambda req: Response(FILE_BYTES + b"x")
    path, _ = download("emails", "out/id", "extra-byte.bin", 1)
    assert not path.exists() and len(case.sink.requests()) == before + 2

    replace_policy[0] = policy | {"limits": limits | {"domains.get": {"bytes": 4096}}}
    path, _ = download("receiving", "incoming", "policy-changed.bin", 1)
    assert replaced[0] and not path.exists() and len(case.sink.requests()) == before + 2
    case.command("auth", "logout", "--account", "reader")
    requests = len(case.api.requests())
    case.operation("domains.get", "reader", "--id", "d-1", code=3)
    assert len(case.api.requests()) == requests


if __name__ == "__main__":
    with fixture(sys.argv[1]) as active:
        exercise(active)
