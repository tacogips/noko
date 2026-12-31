"""Registered Noko X commands and catalog launch with network disabled."""
import argparse
import json
from pathlib import Path
import re
import sys
import tempfile

from account_fixture import exercise_auth
from journeys import private_definition
from writer_vectors import VECTORS, compact

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds


FAMILY = ("connector", "x")
HELP_ID = re.compile(rb"^  noko\.connector\.x\.(\S+)  ", re.MULTILINE)
INVENTORY = Path(__file__).resolve().parents[2] / "native_completion" / "social" / "inventory.json"
CANARY = "synthetic-no-echo-canary"
NO_DIGEST = {"operation": "no-digest-output",
             "upstream": [{"output": {"payload": {"persisted": True, "maxFetchedPostId": "42"}}}]}


class Noko:
    def __init__(self, binary, root, launch):
        self.binary, self.root, self.launch = binary, root, launch

    def call(self, *args, code=0, data=None, fds=(), diagnostic=None):
        flags = {}
        if fds:
            fd_env(flags, fds)
        got = self.launch(self.binary, args, self.root, None, data=data, flags=flags, fds=fds)
        assert not any(canary in (got.stdout + got.stderr) for canary in
                       (CANARY.encode(), b"synthetic-x")), ("printed protected input", args[:3])
        assert got.returncode == code, (args[:4], code, got.returncode)
        if not code:
            assert not got.stderr, ("unexpected success diagnostic", args[:4])
        else:
            assert not got.stdout and got.stderr, ("failure output contract", args[:4])
        if diagnostic is not None:
            assert got.stderr == diagnostic, (args[:4], got.stderr)
        return got.stdout


def discovery(cli):
    frozen = json.loads(INVENTORY.read_bytes())["x"]
    expected = set(frozen["executable"])
    assert len(expected) == len(frozen["executable"]) == 65
    listing = cli.call(*FAMILY, "--help", "--operations")
    names = [name.decode() for name in HELP_ID.findall(listing)]
    assert len(names) == len(expected) and set(names) == expected
    caps = cli.call(*FAMILY, "capabilities", "list").decode().splitlines()
    assert len(caps) == len(expected) and set(caps) == expected
    blocks = []
    for name in names:
        block = cli.call(*FAMILY, name, "--help", "--operation")
        assert HELP_ID.findall(block) == [name.encode()], name
        for field in ("syntax", "example", "effect", "auth", "limit", "grant", "result"):
            assert f"    {field}:".encode() in block, (name, field)
        blocks.append(block)
    assert b"".join(blocks) == listing
    assert cli.call("help", *FAMILY) == cli.call(*FAMILY, "--skill")
    cli.call(*FAMILY, "health")
    version = cli.call(*FAMILY, "version")
    for alias in ("--version", "-V"):
        assert cli.call(*FAMILY, alias) == version
    cli.call(*FAMILY, "stream", "--help")

    for denied in [*frozen["schemaOnly"], "rules.validate", "media.initialize", "media.status",
                   "cache.author.read", "cache.author.write", "cache.usage.read", "cache.usage.write",
                   "memory.read", *("digest." + name for name in (
                       "read-state", "normalize-fetched-posts", "validate-summary-output",
                       "persist-state", "no-digest-output"))]:
        cli.call(*FAMILY, denied, "--help", "--operation", code=2)
        cli.call(*FAMILY, denied, "--account", "xr", "--grant", denied, code=2)


def cli_admission(cli):
    base = (*FAMILY, "account_me", "--account", "xr", "--grant", "account_me", "--select", "id")
    cases = (
        (*base, "--token", CANARY),
        (*base, "--token=" + CANARY),
        (*base, "--origin", "https://fixture.invalid"),
        (*base, "--credential", "application"),
        (*base, "--select", "text"),
        (*base, "--arguments", '{"extra":"no"}'),
        (*base, "--timeout-ms", "600001"),
        (*base, "--plan"),
        (*base, "--status", "11" * 16),
        (*base, "--help", "--arguments", CANARY),
        (*FAMILY, "create_post", "--account", "xw", "--grant", "create_post", "--select", "id",
         "--arguments", '{"text":"' + CANARY + '","t\\u0065xt":"duplicate"}', "--plan"),
        (*FAMILY, "create_list", "--account", "xw", "--grant", "create_list", "--select", "*",
         "--arguments", '{"name":"List"}', "--plan"),
        (*FAMILY, "graphql", "query", "query { usersGet(id:\"42\") { id } }",
         "--account", "xr", "--grant", "users.get"),
    )
    for argv in cases:
        cli.call(*argv, code=2)
    for case in VECTORS:
        argv = case.argv()
        idx = argv.index("--grant")
        cli.call(*FAMILY, *argv[:idx], *argv[idx + 2:], "--plan", code=2)
        cli.call(*FAMILY, *case.argv(grant="account_me"), "--plan", code=2)
    assert not any(cli.root.iterdir()), "help or rejected operands opened a private store"

    digest = (*FAMILY, "digest", "--account", "xr", "--grant", "digest",
              "--related-grant", "digest.no-digest-output@xr", "--select", "payload")
    raw = compact(NO_DIGEST).encode()
    for args, source in (
        ((*digest, "--plan"), raw), ((*digest, "--token", CANARY), raw),
        ((*digest, "--arguments", compact({"input": NO_DIGEST})), raw),
        (digest, compact(NO_DIGEST | {"operation": "persist-state"}).encode()),
    ):
        cli.call(*args, data=source, code=2)
    selected = json.loads(cli.call(*digest, data=raw))
    assert selected["status"] == "no_digest" and selected["shouldSendTelegram"] is False
    assert selected["persisted"] is True and selected["maxFetchedPostId"] == "42"
    assert not any(cli.root.iterdir()), "pure digest opened a private store"


def cli_rules_explicit_null(cli):
    invalid = b"noko: x: invalid operation, operands or grant\n"
    selection = "{when:sent rows:rules{key:id}}"
    for dry, grant, flags in (("true", "rules.validate", ()),
                              ("false", "update_stream_rules", ("--plan",))):
        direct = (
            'mutation {r:updateStreamRules(addJSON:"[]",'
            f'dryRun:{dry},deleteAll:null){selection}}}'
        )
        variable = compact({
            "query": (
                'mutation M($all:Boolean){r:updateStreamRules(addJSON:"[]",'
                f'dryRun:{dry},deleteAll:$all){selection}}}'
            ),
            "variables": {"all": None},
        })
        for document in (direct, variable):
            cli.call(*FAMILY, "graphql", "query", document, "--account", "xw", "--grant", grant,
                     *flags, code=2, diagnostic=invalid)
    assert not any(cli.root.iterdir()), "rejected GraphQL rules opened a private store"


def register(cli, fds, name, native, *, accepted=True):
    source, exact = private_definition(cli.root / "project", name, native)
    result = cli.call("workflow", "register", source.name, "--output", "json", fds=fds,
                      code=0 if accepted else 1)
    if not accepted:
        cli.call("workflow", "catalog", "show", name, fds=fds, code=1)
        return None
    assert json.loads(result)["id"] == name
    snapshot = json.loads(cli.call("workflow", "catalog", "show", name, fds=fds))["snapshot"]
    assert cli.call("workflow", "catalog", "export", name, snapshot, fds=fds) == exact
    return snapshot


def saved_catalog(cli):
    for name in ("config", "store", "project", "runs"):
        (cli.root / name).mkdir(mode=0o700)
    with fixture_fds(cli.root) as fds:
        cli.call("workflow", "catalog", "init", fds=fds)
        cases = [
            ("collect-empty", "collect", {"input": {"version": "1", "options": {"mode": "lookup",
              "expectedAccount": "9", "expectedHandle": "owner", "ids": []}}, "select": "payload"}),
            ("digest-pure", "digest", {"input": NO_DIGEST, "select": "payload"}),
            ("digest-read", "digest", {"input": {"operation": "read-state"}, "select": "payload"}),
            ("digest-normalize", "digest", {"input": {"operation": "normalize-fetched-posts"}, "select": "payload"}),
            ("digest-validate", "digest", {"input": {"operation": "validate-summary-output"}, "select": "payload"}),
            ("digest-persist", "digest", {"input": {"operation": "persist-state", "upstream": [
                {"output": {"payload": {"maxFetchedPostId": "42"}}}]}, "select": "payload"}),
            ("rules-validate", "update_stream_rules", {"select": "summary", "dryRun": True, "deleteAll": True,
                                                     "addJSON": '[{"value":"synthetic"}]'}),
            ("rules-live", "update_stream_rules", {"select": "summary", "dryRun": False,
                                                 "addJSON": '[{"value":"synthetic"}]'}),
            ("ordered-origin", "hide_reply", {"select": "ok", "postId": "42", "hidden": False,
                                             "origin": "api.twitter.com", "credential": "oauth1"}),
        ]
        for user_cache, usage_cache in ((False, False), (True, False), (False, True), (True, True)):
            name = f"collect-cache-{int(user_cache)}{int(usage_cache)}"
            options = {"expectedHandle": "owner", "authorHandles": ["a"],
                       "earliest": "2026-01-01T00:00:00Z", "start": "2026-01-02T00:00:00Z",
                       "end": "2026-01-03T00:00:00Z", "userCache": user_cache,
                       "usageCache": usage_cache}
            cases.append((name, "collect", {"input": {"version": "1", "options": options},
                                            "select": "payload"}))
        snapshots = {}
        for name, operation, operands in cases:
            account = "xr" if operation in ("collect", "digest") else "xw"
            native = {"op": f"x.{operation}", "version": 1, "account": account, "operands": operands}
            snapshots[name] = register(cli, fds, name, native)

        for name, op in (("schema-only", "lists.get"), ("internal-right", "rules.validate")):
            register(cli, fds, name, {"op": "x." + op, "version": 1, "account": "xr",
                                      "operands": {"select": "id"}}, accepted=False)
        for name, operation, account, grant in (
            ("digest-pure", "digest", "xr", "digest"),
            ("collect-empty", "collect", "xr", "collect"),
            ("rules-validate", "update_stream_rules", "xw", "rules.validate"),
        ):
            cli.call(*FAMILY, operation, "--account", account, "--grant", grant,
                     "--plan", "--snapshot", snapshots[name], "--step", "effect", fds=fds, code=2)

        store = cli.root / "runs"
        digest = ("--connector-grant", "x.digest@xr",
                  "--connector-related-grant", "digest.no-digest-output@xr")
        run = ("workflow", "run", "--store", str(store), "--run-id", "27",
               "--catalog-snapshot", snapshots["digest-pure"], "--authorize-launch")
        # Refused launches use a separate ID so they cannot consume the positive case.
        denied = (*run[:5], "28", *run[6:])
        cli.call(*denied, "--connector-grant", "x.account_me@xr", fds=fds, code=1)
        cli.call(*denied, *digest, "--connector-apply", "11" * 16, fds=fds, code=1)
        for index, name, rights in (
            (31, "rules-validate", ("--connector-grant", "x.update_stream_rules@xw")),
            (32, "rules-live", ("--connector-grant", "x.rules.validate@xw")),
            (33, "ordered-origin", ("--connector-grant", "x.hide_reply@xw")),
            (34, "collect-cache-10", ("--connector-grant", "x.collect@xr",
                "--connector-related-grant", "account_me@xr",
                "--connector-related-grant", "search_posts@xr")),
            (35, "collect-cache-11", ("--connector-grant", "x.collect@xr",
                "--connector-related-grant", "account_me@xr",
                "--connector-related-grant", "search_posts@xr",
                "--connector-related-grant", "cache.author.read@xr")),
        ):
            cli.call("workflow", "run", "--store", str(store), "--run-id", str(index),
                     "--catalog-snapshot", snapshots[name], "--authorize-launch", *rights,
                     fds=fds, code=1)
        cli.call(*run, *digest, fds=fds)
        record_dir = store / "h-000000000000001b"
        records = {p.name: p.read_bytes() for p in record_dir.glob("r-*")}
        assert sum(b'"status":"no_digest"' in data for data in records.values()) == 1
        assert not any(CANARY.encode() in data for data in records.values())
        cli.call("workflow", "resume", "--store", str(store), "--run-id", "27",
                 "--authorize-launch", *digest, fds=fds)
        assert {p.name: p.read_bytes() for p in record_dir.glob("r-*")} == records


def exercise_cli(binary, root, isolated_run, *, driver, openssl):
    home = root / "shipping-cli"
    home.mkdir(mode=0o700)
    cli = Noko(binary, home, isolated_run)
    discovery(cli)
    cli_admission(cli)
    cli_rules_explicit_null(cli)
    exercise_auth(cli, driver, openssl)
    saved_catalog(cli)
    print("X shipping CLI and catalog assertions complete")


def main():
    if not __debug__:
        raise RuntimeError("X acceptance requires enabled assertions")
    from probe import isolated_run
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--noko", required=True, type=lambda p: str(Path(p).resolve(strict=True)))
    cli.add_argument("--work-root", required=True, type=Path)
    cli.add_argument("--driver", required=True, type=lambda p: str(Path(p).resolve(strict=True)))
    cli.add_argument("--openssl", required=True, type=Path)
    args = cli.parse_args()
    with tempfile.TemporaryDirectory(prefix="x-cli-", dir=args.work_root) as temp:
        exercise_cli(args.noko, Path(temp).resolve(), isolated_run, driver=args.driver, openssl=args.openssl)


if __name__ == "__main__":
    main()
