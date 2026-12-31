"""W1 native CLI, local GraphQL translation, OAuth and download boundaries."""

import base64
import hashlib
import json
import sys

from peer import HOST, TENANT, TOKEN, entry, fixture, private, row

BINARY = b"\x00Wrike\xff\x01\x02\r\n"


def main(binary):
    mode = {"reply": "normal", "swapped": None, "challenge": None}

    def responder(request):
        method, path, query, form, authorization, host = request
        assert host == HOST
        if path == "/oauth2/token":
            assert method == "POST" and authorization is None
            assert form["client_id"] == ["fixture-client"] and form["client_secret"] == ["fixture-client-secret"]
            if form["grant_type"] == ["authorization_code"]:
                verifier = form["code_verifier"][0]
                mode["challenge"] = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
                assert len(verifier) == 43 and form["code"] == ["fixture-code"]
            else:
                assert form["grant_type"] == ["refresh_token"] and form["refresh_token"] == ["fixture-refresh"]
            return 200, {"host": "app-eu.wrike.com" if mode["reply"] == "foreign-token" else HOST,
                         "account_id": TENANT, "scope": "wsReadOnly", "access_token": TOKEN,
                         "refresh_token": "fixture-refresh", "expires_in": 3600, "token_type": "bearer"}
        assert method == "GET" and authorization and authorization.startswith("Bearer ")
        if path == "/api/v4/attachments/A/download":
            if mode["swapped"]:
                destination = mode["swapped"]
                destination.parent.rename(destination.parent.with_name("relocated"))
                destination.parent.mkdir(mode=0o700)
                destination.write_bytes(b"replacement")
            return 200, ("application/octet-stream", BINARY)
        if path == "/api/v4/tasks/T":
            if mode["reply"] == "duplicate":
                return 200, b'{"data":[{"id":"T","\\u0069d":"T"}]}'
            if mode["reply"] == "trailing":
                return 200, b'{"data":[{"id":"T"}]}{}'
            if mode["reply"] == "bad-id":
                return 200, {"data": [row("WRONG")]}
            return 200, {"data": [row("T", title="a task", description="private detail",
                                     dates={"duration": 3}, parentIds=["F"])]}
        if path == "/api/v4/folders/F/tasks":
            assert query["pageSize"] in (["100"], ["1000"])
            if mode["reply"] == "range":
                assert not form and len(query["updatedDate"]) == 1
                assert json.loads(query["updatedDate"][0]) == {"start": "2026-10-01T00:00:00Z",
                                                              "end": "2026-10-31T23:59:59Z"}
            parent = "OTHER" if mode["reply"] == "wrong-folder" else "F"
            if query.get("nextPageToken") == ["page2"]:
                return 200, {"data": [row("P2", title="second", parentIds=["F"])],
                             **({"nextPageToken": "page2"} if mode["reply"] == "cursor-cycle" else {})}
            return 200, {"data": [row("T", title="first", parentIds=[parent])], "nextPageToken": "page2"}
        if path == "/api/v4/folders/F":
            return 200, {"data": [row("F", title="a folder", project={"authorId": "OWNER"})]}
        if path == "/api/v4/folders/F/folders":
            return 200, {"data": [row("CHILD", title="child", parentIds=["F"])]}
        if path == "/api/v4/tasks/T/attachments":
            return 200, {"data": [row("A", name="asset", taskId="T")]}
        if path == "/api/v4/attachments/A":
            return 200, {"data": [row("A", name="asset", size=len(BINARY))]}
        raise AssertionError(request[:4])

    with fixture(binary, responder) as (cli, peer):
        cli.wrike("--help", result=False)
        cli.wrike("auth", "login", "--help", result=False)
        cli.op("tasks.get", "read", "--id", "T", "--bogus", "x", expected=2, result=False)
        assert not (cli.root / "credentials").exists()
        download_dir = cli.root / "downloads"
        download_dir.mkdir(mode=0o700)
        destination = download_dir / "asset.bin"
        rights = [
            entry("tasks.get", "task", "T"), entry("tasks.list", "folder", "F", items=1000),
            entry("folders.get", "folder", "F"), entry("folders.list", "folder", "F"),
            entry("attachments.get", "attachment", "A"), entry("attachments.list", "task", "T"),
            entry("attachments.download", "attachment", "A", sink=destination, limit=len(BINARY)),
        ]
        cli.policy("read", "reader", rights, kind="oauth")
        denied, err = cli.oauth("read", lambda state: [("state", state), ("error", "access_denied")], expected=3)
        assert b"denied" in err and peer.count() == 0
        duplicate, err = cli.oauth("read", lambda state: [("state", state), ("state", state),
                                                          ("code", "fixture-code")], expected=3)
        assert b"callback" in err and peer.count() == 0
        mode["reply"] = "foreign-token"
        _, err = cli.oauth("read", lambda state: [("state", state), ("code", "fixture-code")], expected=3)
        assert b"exchange refused" in err and peer.count() == 1
        mode["reply"] = "normal"
        opened, login = cli.oauth("read", lambda state: [("state", state), ("code", "fixture-code")])
        assert login["generation"] == 1 and peer.count() == 2
        assert len({denied["state"][0], duplicate["state"][0], opened["state"][0]}) == 3
        assert opened["code_challenge"] == [mode["challenge"]]
        initial = cli.wrike("auth", "status", "--account", "read")
        assert initial["role"] == "reader" and initial["host"] == HOST
        refreshed = cli.wrike("auth", "refresh", "--account", "read")
        assert refreshed["generation"] == 2
        reopened = cli.wrike("auth", "status", "--account", "read")
        assert reopened["login"] == initial["login"] and reopened["generation"] == 2
        before = peer.count()
        cli.op("tasks.get", "read", "--host", "app-eu.wrike.com", "--id", "T", expected=3, result=False)
        cli.op("tasks.list", "read", "--folder-id", "OTHER", expected=3, result=False)
        cli.op("tasks.get", "read", "--id", "../T", expected=2, result=False)
        assert peer.count() == before

        assert cli.op("tasks.get", "read", "--id", "T", "--select", "key:id title") == {
            "data": {"task": {"key": "T", "title": "a task"}}}
        assert cli.op("folders.get", "read", "--id", "F", "--select", "id project { lead: authorId }") == {
            "data": {"folder": {"id": "F", "project": {"lead": "OWNER"}}}}
        assert cli.op("folders.list", "read", "--folder-id", "F")["data"]["folders"] == [{"id": "CHILD", "title": "child"}]
        assert cli.op("attachments.list", "read", "--task-id", "T")["data"]["attachments"][0]["id"] == "A"
        assert cli.op("attachments.get", "read", "--id", "A", "--select", "id size")["data"]["attachment"] == {
            "id": "A", "size": len(BINARY)}

        source = 'query load($id: ID!) { first: task(id:$id) { ...TaskFields } folder(id:"F") { id } } fragment TaskFields on Task { label:title }'
        query_file = private(cli.work / "query.graphql", source.encode())
        variables = private(cli.work / "variables.json", b'{"id":"T"}')
        grants = ["--account", "read", "--grant", "tasks.get", "--grant", "folders.get"]
        assert cli.wrike("query-file", query_file, *grants, "--operation", "load", "--variables-file", variables) == {
            "data": {"first": {"label": "a task"}, "folder": {"id": "F"}}}
        assert cli.wrike("operation", "tasks.get", "--account", "read", "--grant", "tasks.get",
                         "--variables", '{"id":"T"}', "--select", "id") == {"data": {"task": {"id": "T"}}}
        before = peer.count()
        cli.wrike("query", source, "--account", "read", "--grant", "tasks.get", "--variables", '{"id":"T"}',
                  expected=2, result=False)
        for document in [
            '{ task(id:"T") { unknown } }',
            '{ task(id:"T") { ...A } } fragment A on Task { ...B } fragment B on Task { ...A }',
            '{ ' + ' '.join(f'a{i}:task(id:"T") {{ id }}' for i in range(11)) + ' }',
            'mutation change { deleteGroup(groupId:"G") { id } }',
            '{ tasks(scope:{folderId:"F"},page:{pageSize:1000.0}) { nodes {id} } }',
            '{ tasks(scope:{folderId:"F"},page:{pageSize:1001}) { nodes {id} } }',
            '{ task(id:"T") { dates { duration { deeper } } } }',
        ]:
            cli.wrike("query", document, *grants, "--grant", "tasks.list", expected=2, result=False)
        cli.wrike("query", '{ task(id:"T") { id } }', *grants, "--variables", '{"x":1,"\\u0078":2}',
                  expected=2, result=False)
        private(query_file, b" " * (64 * 1024 + 1))
        cli.wrike("query-file", query_file, *grants, expected=2, result=False)
        ceiling = b'{task(id:"T"){id}}'
        private(query_file, ceiling + b" " * (64 * 1024 - len(ceiling)))
        assert peer.count() == before
        assert cli.wrike("query-file", query_file, *grants)["data"]["task"] == {"id": "T"}

        assert len(cli.op("tasks.list", "read", "--folder-id", "F")["data"]["tasks"]["nodes"]) == 2
        mode["reply"] = "range"
        ranged = cli.wrike("query", '{ tasks(scope: {folderId:"F"}, updatedDate: '
                           '{start:"2026-10-01T00:00:00Z", end:"2026-10-31T23:59:59Z"}) { nodes { id } } }',
                           "--account", "read", "--grant", "tasks.list")
        assert ranged == {"data": {"tasks": {"nodes": [{"id": "T"}, {"id": "P2"}]}}}
        mode["reply"] = "normal"
        page = cli.op("tasks.list", "read", "--folder-id", "F", "--page-size", "1000")["data"]["tasks"]
        assert len(page["nodes"]) == 1 and page["pageInfo"]["nextPageToken"] == "page2"
        for scenario in ("wrong-folder", "cursor-cycle"):
            mode["reply"] = scenario
            assert not cli.op("tasks.list", "read", "--folder-id", "F", expected=3, result=False)
        for scenario in ("duplicate", "trailing", "bad-id"):
            mode["reply"] = scenario
            assert not cli.op("tasks.get", "read", "--id", "T", expected=3, result=False)
        mode["reply"] = "normal"

        before = peer.count()
        cli.op("attachments.download", "read", "--id", "A", "--destination", destination,
               "--sink-grant", destination.with_name("wrong"), expected=2, result=False)
        assert peer.count() == before
        download = ["--id", "A", "--destination", destination, "--sink-grant", destination]
        saved = cli.op("attachments.download", "read", *download)["data"]["attachmentDownload"]
        assert saved["byteCount"] == len(BINARY) and saved["contentType"] == "application/octet-stream"
        assert destination.read_bytes() == BINARY and (destination.stat().st_mode & 0o777) == 0o600
        before = peer.count()
        cli.op("attachments.download", "read", *download, expected=3, result=False)
        assert peer.count() == before
        destination.unlink()
        mode["swapped"] = destination
        cli.op("attachments.download", "read", *download, expected=(3, 4), result=False)
        assert destination.read_bytes() == b"replacement"
        assert not (cli.root / "relocated" / destination.name).exists()
        assert not list(cli.root.rglob("*.part"))
        cli.wrike("auth", "logout", "--account", "read")
        before = peer.count()
        cli.op("tasks.get", "read", "--id", "T", expected=3, result=False)
        assert peer.count() == before

        token_rights = [entry("tasks.get", "task", "T")]
        policy = cli.policy("opaque", "reader", token_rights)
        raw = json.dumps({"access_token": "a" * (16 * 1024), "host": HOST,
                          "scope": "wsReadOnly", "account_id": TENANT}).encode()
        bound = raw + b" " * (1024 * 1024 - len(raw))
        token_path = private(cli.root / "token.json", bound)
        login_args = ["auth", "login", "--host", HOST, "--role", "reader", "--account", "opaque",
                      "--policy", policy.name, "--token-file", token_path.name]
        assert cli.wrike(*login_args)["generation"] == 1
        private(token_path, bound + b" ")
        cli.wrike(*login_args, expected=3, result=False)
        oversized_secret = json.loads(raw)
        oversized_secret["access_token"] += "a"
        private(token_path, json.dumps(oversized_secret).encode())
        cli.wrike(*login_args, expected=3, result=False)
        assert cli.wrike("auth", "status", "--account", "opaque")["generation"] == 1
        before = peer.count()
        record = cli.root / "credentials" / "wrike" / "opaque.cred"
        original = record.read_bytes()
        for replacement in [
            original.replace(b'"origin":"https://www.wrike.com"', b'"origin":"https://app-eu.wrike.com"'),
            original.replace(b'"role":"reader"', b'"role":"writer"'),
            original.replace(b'"subject":"tenant-fixture"', b'"subject":"wrong"'),
            original.replace(b'"operation":"tasks.get"', b'"operation":"groups.delete"'),
            b"\n".join(line for line in original.split(b"\n") if not line.startswith(b"policy ")),
        ]:
            private(record, replacement)
            cli.op("tasks.get", "opaque", "--host", HOST, "--id", "T", expected=3, result=False)
        private(record, original)
        assert peer.count() == before


if __name__ == "__main__":
    main(sys.argv[1])
