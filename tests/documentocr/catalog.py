from fixture import *


def test(f):
    # Independently reconstruct the expected descriptor metadata from the
    # pinned historical blobs, including methods intentionally not executable.
    commit = "a5e62e1aa6e2420f1a24de437dcba95ebf516340"
    def methods(node):
        yield from node.get("methods", {}).values()
        for child in node.get("resources", {}).values():
            yield from methods(child)

    for version, count in (("v1", 42), ("v1beta3", 48)):
        source = f"crates/plugins/google-document-ocr/core/src/discovery/documentai-{version}.json"
        old = json.loads(subprocess.check_output(["git", "show", f"{commit}:{source}"], cwd=ROOT))
        expected = {row["id"]: row for row in methods(old)}
        rows = f.run("connector", FAMILY, "discovery", "--version", version)
        assert len(rows) == count and {r["id"] for r in rows} == expected.keys()
        for r in rows:
            m = expected[r["id"]]
            role = ("deleter" if m["httpMethod"] == "DELETE" or r["id"].endswith(".batchDeleteDocuments")
                    else "reader" if m["httpMethod"] == "GET" or r["id"].endswith(".listDocuments")
                    else "writer")
            assert (r["path"], r["method"], r["role"]) == (m["path"], m["httpMethod"], role)
            assert r["parameters"] == old["parameters"] | m.get("parameters", {})

    listing, documents = BASE + "list", BASE + "dataset.listDocuments"
    f.oauth_audience = "mismatched-fixture-client"
    assert f.login("refused", "reader", {listing: limit(100, 5)}, target(), expected=(5,)) is None
    f.oauth_audience = CLIENT
    exchanged = len(f.oauth.requests)
    assert f.login("duplicate", "reader", {listing: limit(100, 5)}, target(), expected=(5,), duplicate=True) is None
    assert len(f.oauth.requests) == exchanged
    f.login("read", "reader", {listing: limit(100, 5)}, target())
    f.login("beta", "reader", {documents: limit(100, 5)}, target("v1beta3", processor="scanner"))
    assert f.api.requests == [] and f.storage.requests == []
    f.api_action = lambda req: answer({"processors": [{"name": PROCESSOR}], "nextPageToken": "a/b +"} if
                                      "pageToken=" not in req["path"] else {"nextPageToken": None})
    got = f.command("documentai." + listing, "read", *argv("--all-pages", "--page-size", "3"))
    assert len(got) == 2
    assert [r["path"] for r in f.api.requests] == [
        f"/v1/{PROJECT}/processors?pageSize=3",
        f"/v1/{PROJECT}/processors?pageSize=3&pageToken=a%2Fb%20%2B"]
    assert f.api.header_values("Authorization") == [[f"Bearer {f.token('read')}"]] * 2
    assert all(r["method"] == "GET" and r["body"] == b"" for r in f.api.requests)
    begin = len(f.api.requests)
    f.api_action = lambda req: answer({"nextPageToken": "second"}) if "pageToken" not in json.loads(req["body"]) else answer({})
    got = f.command(documents, "beta", "--version", "v1beta3", *argv("--processor", "scanner",
                    "--all-pages", "--body", '{"filter":"state=LABELED","skip":2,"returnTotalSize":true,"pageSize":5}'))
    assert len(got) == 2
    assert [json.loads(r["body"]) for r in f.api.requests[begin:]] == [
        {"filter": "state=LABELED", "skip": 2, "returnTotalSize": True, "pageSize": 5},
        {"filter": "state=LABELED", "skip": 2, "returnTotalSize": True, "pageSize": 5, "pageToken": "second"}]
    assert all(r["method"] == "POST" and r["path"] == f"/v1beta3/{PROCESSOR}/dataset:listDocuments"
               for r in f.api.requests[begin:])

    no_request = len(f.api.requests)
    f.command(listing, "read", *argv("--all-pages", "--page-token", "initial"), expected=(2,))
    f.command(documents, "beta", "--version", "v1beta3", *argv("--processor", "scanner",
              "--all-pages", "--body", '{"pageToken":null}'), expected=(2,))
    f.command(documents, "beta", *argv("--processor", "scanner"), expected=(2,))
    f.command(listing, "read", "--project", "demo", "--location", "eu", expected=(3,))
    f.command(listing, "read", *argv(), grant="documentai." + listing, expected=(2,))
    f.command(listing, "read", *argv("--method", "DELETE"), expected=(2,))
    f.command(BASE + "delete", "read", *argv("--processor", "scanner"), expected=(2,))
    assert len(f.api.requests) == no_request
    for value in ("repeat", 5, {}, []):
        f.api_action = lambda req: answer({"nextPageToken": value})
        assert f.command(listing, "read", *argv("--all-pages"), expected=(1,)) is None
    f.api_action = lambda req: answer({"nextPageToken": "exhausted"})
    assert f.command(listing, "read", *argv("--all-pages", "--page-limit", "1"), expected=(1,)) is None

    lifecycle = ("--account", "read", "--service", FAMILY + ":reader")
    f.run("google", "auth", "status", *lifecycle)
    f.run("google", "auth", "refresh", *lifecycle)
    f.run("google", "auth", "revoke", *lifecycle, "--confirm-account", "read")
    denied = len(f.api.requests)
    f.command(listing, "read", *argv(), expected=(3,))
    assert len(f.api.requests) == denied
    f.run("google", "auth", "logout", "--account", "beta", "--service", FAMILY + ":reader")


if __name__ == "__main__":
    main(test)
