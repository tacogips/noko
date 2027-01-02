"""Verdicts of the appearance write races of check.py.

One writer must succeed with its exact view and the other must get the refusal
that this route documents. A missing, malformed or unrelated result is no
refusal. tests/adapters_test.py is its control. Standard library only.
"""
# The one redacted owner failure of odin/cmd/noko/config_server_darwin.odin.
FAILURE_BODY = '{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}'
# (exit, stdout, stderr) of a `config set` that lost: the winner published
# first, or still holds the profile lock.
CLI_REFUSALS = (
    (3, "", "noko: error: config.set: expected revision does not match the stored revision\n"),
    (1, "", "noko: error: config.set: profile is locked by another writer\n"),
)


def succeeded(served, view):
    """served is (HTTP status, body text, parsed body)."""
    status, _, doc = served
    return status == 200 and doc == {"data": {"updateAppearanceConfiguration": view}}


def refused(served):
    status, text, _ = served
    return status == 200 and text == FAILURE_BODY


def two_hosts(results, views):
    """The index of the winning host, or None if this was not one win and one
    documented refusal."""
    for winner in (0, 1):
        if succeeded(results[winner], views[winner]) and refused(results[1 - winner]):
            return winner
    return None


def host_and_cli(served, command, view):
    """"graphql" or "cli" for the winner, else None. command is (exit, stdout,
    stderr) of `config set run_store`, view the winning host's view."""
    if succeeded(served, view) and command in CLI_REFUSALS:
        return "graphql"
    if refused(served) and command == (0, f"updated run_store; revision {view['revision']}\n", ""):
        return "cli"
    return None
