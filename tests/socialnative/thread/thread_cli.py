"""Exercise shipped Threads registration and saved local execution in an isolated work root."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds


def exercise(cli, home):
    for name in ("config", "store", "project", "runs"):
        (home / name).mkdir(mode=0o700)

    def run(*args, expected=0, catalog=False):
        def invoke(fds=()):
            env = {"HOME": str(home), "PATH": os.defpath, "LANG": "C"}
            if fds:
                fd_env(env, fds)
            result = subprocess.run(
                [cli, *map(str, args)], env=env, cwd=home, pass_fds=fds,
                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30,
            )
            if expected is None:
                assert result.returncode > 0, (args, result.stdout)
            else:
                assert result.returncode == expected, (args, result.returncode, result.stderr)
            return result.stdout
        if not catalog:
            return invoke()
        with fixture_fds(home) as fds:
            return invoke(fds)

    rows = run("connector", "thread", "--help", "--operations")
    expected = """
    app-token approve-reply auth-url container-status conversation create delete ghost-posts
    hide-reply ignore-reply insights intent-follow intent-post keyword-search location location-search
    me mentions oauth-exchange oembed pending-replies post posts profile-lookup profile-posts publish
    publishing-limit replies repost reposts token-debug token-long-lived token-refresh unhide-reply
    user-insights webhook-parse webhook-verify
    """.split()
    actual = {word.removeprefix("noko.connector.thread.") for word in rows.split()
              if word.startswith("noko.connector.thread.")}
    assert actual == set(expected), actual.symmetric_difference(expected)
    for op in expected:
        assert f"noko.connector.thread.{op}" in run("connector", "thread", op, "--help", "--operation")
    prefix = ("connector", "thread", "intent-post", "--account", "tr", "--grant", "intent-post")
    result = run(*prefix, "--text", "a + b", "--tag=bird")
    assert result == "https://www.threads.com/intent/post?text=a+%2B+b&tag=bird\n"
    run(*prefix, "--text", "a", "--text", "b", expected=2)
    run(*prefix, "--text", "a", "--help", "--operation", expected=2)
    run("connector", "thread", "me", "--account", "tr", "--grant", "post", expected=2)

    run("workflow", "catalog", "init", catalog=True)
    source = {
        "format": "noko-plan-2", "id": "thread-intent", "entryStepId": "start",
        "nodes": [
            {"id": "start", "kind": "literal", "text": "ready"},
            {"id": "operation", "kind": "native",
             "native": {"op": "thread.intent-post", "version": 1, "account": "tr",
                        "operands": {"text": "a + b", "tag": "bird"}}},
        ],
        "steps": [{"id": "start", "nodeId": "start"}, {"id": "compose", "nodeId": "operation"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "compose"}}],
    }
    definition = home / "project" / "thread-intent.json"
    definition.write_text(json.dumps(source) + "\n")
    definition.chmod(0o600)
    run("workflow", "register", definition.name, "--output", "json", catalog=True)
    snapshot = json.loads(run("workflow", "catalog", "show", "thread-intent", catalog=True))["snapshot"]
    preview = (*prefix, "--plan", "--snapshot", snapshot, "--step", "compose")
    assert "ready" in run(*preview, catalog=True)
    run(*preview, "--text", "surplus", expected=2, catalog=True)
    run(*prefix, "--plan", "--snapshot", snapshot, "--step", "missing", expected=None, catalog=True)
    # A saved operation cannot borrow another operation or family grant.
    right = ("--authorize-launch", "--connector-grant", "thread.intent-post@tr")
    run("workflow", "run", "--store", home / "runs", "--run-id", 1, "--catalog-snapshot", snapshot,
        "--authorize-launch", "--connector-grant", "thread.me@tr", expected=None, catalog=True)
    run("workflow", "run", "--store", home / "runs", "--run-id", 2, "--catalog-snapshot", snapshot,
        *right, catalog=True)
    run("workflow", "resume", "--store", home / "runs", "--run-id", 2, *right)
    results = [path.read_text() for path in (home / "runs" / "h-0000000000000002").glob("r-*")]
    assert sum("https://www.threads.com/intent/post?text=a+%2B+b&tag=bird" in item for item in results) == 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("noko", type=Path)
    parser.add_argument("--work-root", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="thread-cli-", dir=args.work_root) as name:
        exercise(args.noko.resolve(), Path(name))


if __name__ == "__main__":
    main()
