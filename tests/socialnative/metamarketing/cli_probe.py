#!/usr/bin/env python3
"""Check shipping Meta discovery, schema-5 publication and saved admission offline."""
import argparse
import hashlib
import json
from pathlib import Path
import shlex
import sys
from tempfile import TemporaryDirectory
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery import CLI, HELP_ID, definition, fixture_fds

from probe import DELETIONS, HISTORICAL_OPERATIONS, OPERATIONS, PAUSED


FAMILY = ("connector", "meta-marketing")
REVIEW = (
    "plan.reconcile", "--account", "fw", "--grant", "plan.reconcile",
    "--related-grant", "plan.apply@fw", "--target-account", "act_123",
    "--api-version", "v25.0", "--input", "pause.json", "--read-grant", "pause.json",
    "--intent", "12" * 16, "--reader-account", "fr", "--reader-grant", "graph.get",
)


def help_parity(cli, family, operations):
    listing = cli.call(*family, "--help", "--operations")
    stem = f"noko.connector.{family[-1]}.".encode()
    expected = {stem + name.encode() for name in operations}
    named = HELP_ID.findall(listing)
    assert len(named) == len(expected) and set(named) == expected
    display = {}
    for qualified in named:
        name = qualified[len(stem):].decode()
        block = cli.call(*family, name, "--help", "--operation")
        assert HELP_ID.findall(block) == [qualified], block
        assert all(f"    {label}:".encode() in block for label in
                   ("syntax", "example", "effect", "auth", "limit", "grant", "result"))
        assert [line.split(b":", 1)[1].strip() for line in block.splitlines()
                if line.startswith(b"    grant:")] == [name.encode()]
        example = shlex.split(next(line.split(":", 1)[1] for line in block.decode().splitlines()
                                   if line.startswith("    example:")))
        assert example[:4] == ["noko", *family, name]
        grant = example.index("--grant")
        assert example[grant + 1] == name
        cli.call(*example[1:grant], *example[grant+2:], codes=(2,))
        display[name] = (block, example[4:])
    assert listing == b"".join(block for block, _ in display.values())
    skill = cli.call(*family, "--skill")
    assert skill == cli.call("help", *family)
    assert skill.endswith(cli.call(*family, "--help"))
    cli.call(*family, "--help", "--operations", codes=(1,), closed_output=True)
    return display


def replace_flag(arguments, flag, value):
    args = list(arguments)
    args[args.index(flag) + 1] = value
    return args


def register(cli, name, native, *, accepted=True, unused=False, duplicate=False, edit_bytes=None):
    source = definition(name, native)
    if unused:
        source["nodes"].append({"id": "unused", "kind": "native", "native": native})
    data = json.dumps(source, separators=(",", ":")).encode() + b"\n"
    if duplicate:
        data = data.replace(b'"version":1', b'"version":1,"version":1', 1)
    if edit_bytes is not None:
        changed = edit_bytes(data)
        assert changed != data
        data = changed
    path = cli.home / "project" / f"{name}.json"
    path.touch(mode=0o600, exist_ok=False)
    path.write_bytes(data)
    response = cli.call("workflow", "register", path.name, "--output", "json",
                        codes=(0,) if accepted else (1,))
    if not accepted:
        cli.call("workflow", "catalog", "show", name, codes=(1,))
        return None
    assert json.loads(response)["id"] == name
    snapshot = json.loads(cli.call("workflow", "catalog", "show", name))["snapshot"]
    assert cli.call("workflow", "catalog", "export", name, snapshot) == data
    return snapshot


def saved_denials(cli, name, native, snapshot, wrong_right):
    launch = ("workflow", "run", "--store", str(cli.home / "runs"),
              "--run-id", name, "--catalog-snapshot", snapshot, "--authorize-launch")
    correct = f'{native["op"]}@{native["account"]}'
    for flags in ((), ("--connector-grant", wrong_right)):
        cli.call(*launch, *flags, codes=(1,), silence_failure=True)
    cli.call(*launch, "--connector-grant", correct, "--connector-grant", correct,
             codes=(1, 2), silence_failure=True)


def meta_cli(noko, home):
    cli = CLI(noko, home)
    display = help_parity(cli, FAMILY, OPERATIONS)
    assert tuple(display)[:29] == HISTORICAL_OPERATIONS
    assert tuple(display)[29:] == ("plan.reconcile",)
    catalog = json.loads(cli.call(*FAMILY, "catalog", "list"))
    assert [row["qualified"] for row in catalog] == [f"noko.connector.meta-marketing.{name}" for name in OPERATIONS]
    for grant, words, dotted in (*DELETIONS, ("plan.reconcile", ("plan", "reconcile"), None)):
        block, operands = display[grant]
        if dotted is None:
            operands = REVIEW[1:]
        wrong_grants = {" ".join(words), words[-1]}
        if dotted is not None:
            wrong_grants.add(dotted)
            wrong_grants.update(other for other, _, _ in DELETIONS if other != grant)
        for alias in (words, (dotted,)) if dotted else (words,):
            assert cli.call(*FAMILY, *alias, "--help", "--operation") == block
            cli.call(*FAMILY, *alias, "--help", "--operation", "--account", "surplus", codes=(2,))
            cli.call(*FAMILY, *alias, "surplus", "--help", "--operation", codes=(2,))
            cli.call(*FAMILY, *alias, *operands, codes=(1, 3))
            for wrong in sorted(wrong_grants):
                cli.call(*FAMILY, *alias, *replace_flag(operands, "--grant", wrong), codes=(2,))
        for wrong in sorted(wrong_grants):
            cli.call(*FAMILY, grant, *replace_flag(operands, "--grant", wrong), codes=(2,))
    for option in ("--verdict", "--broker-socket", "--journal-dir", "--proof", "--previous",
                   "--apply", "--status", "--confirm", "--snapshot", "--step"):
        cli.call(*FAMILY, *REVIEW, option, "synthetic", codes=(2,))
    cli.call(*FAMILY, *REVIEW, "--plan", codes=(2,))
    for flag in ("--related-grant", "--reader-account", "--reader-grant"):
        index = REVIEW.index(flag)
        cli.call(*FAMILY, *REVIEW[:index], *REVIEW[index + 2:], codes=(2,))
    for flag, bad in (("--intent", "0" * 32), ("--related-grant", "plan.apply@other"),
                      ("--read-grant", "other.json"), ("--reader-grant", "graph.collect"),
                      ("--reader-account", "fw")):
        cli.call(*FAMILY, *replace_flag(REVIEW, flag, bad), codes=(2, 3))
    assert not any(home.iterdir())

    for leaf in ("config", "store", "project", "runs"):
        (home / leaf).mkdir(mode=0o700)
    with fixture_fds(home) as fds:
        cli = CLI(noko, home, fds)
        cli.call("workflow", "catalog", "init")
        read = {"op": "meta-marketing.graph.get", "version": 1, "account": "fr",
                "operands": {"apiVersion": "v25.0", "path": "act_123/campaigns"}}
        snapshot = register(cli, "meta-read", read)
        saved_denials(cli, "1", read, snapshot, "meta-marketing.graph.get@fw")
        register(cli, "meta-wrong-version", {**read, "version": 2}, accepted=False)
        register(cli, "meta-duplicate", read, accepted=False, duplicate=True)
        register(cli, "meta-unused", read, accepted=False, unused=True)
        register(cli, "meta-wrong-arm", {**read, "operands": {"login": "instagram", "accountId": "123"}},
                 accepted=False)
        register(cli, "meta-review", {**read, "op": "meta-marketing.plan.reconcile", "account": "fw"},
                 accepted=False)
        for index, (grant, words, dotted) in enumerate(DELETIONS, 2):
            operation = {"id": "123"} if dotted != "graph.delete" else read["operands"]
            delete = {**read, "op": f"meta-marketing.{grant}", "account": "fd", "operands": operation}
            snapshot = register(cli, f"meta-delete-{index}", delete)
            saved_denials(cli, str(index), delete, snapshot, f"meta-marketing.{grant}@fw")
            register(cli, f"meta-alias-{index}", {**delete, "op": f"meta-marketing.{dotted}"},
                     accepted=False)
            register(cli, f"meta-word-alias-{index}", {**delete, "op": "meta-marketing." + " ".join(words)},
                     accepted=False)

        parent = home
        for name in (".noko", "nokoapp", "metamarketing", "files"):
            parent = parent / name
            parent.mkdir(mode=0o700)
        post = (*FAMILY, "graph", "post", "--account", "offline", "--grant", "graph.post",
                "--target-account", "act_123", "--path", "act_123/campaigns", "--body", PAUSED,
                "--plan-out", "pause.json", "--create-grant", "pause.json")
        start = int(time.time())
        cli.call(*post)
        plan = parent / "pause.json"
        raw = plan.read_bytes()
        saved = json.loads(raw)
        created = saved["created_at"]
        assert start <= created <= int(time.time())
        hashes = [hashlib.sha256(value.encode()).hexdigest()
                  for value in ("act_123", "act_123/campaigns", PAUSED)]
        digest = hashlib.sha256("|".join([*hashes, str(created)]).encode()).hexdigest()
        assert saved == {"schema": 5, "ad_account": "act_123", "operation": "act_123/campaigns",
                         "payload": PAUSED, "created_at": created, "digest": digest}
        cli.call(*post, codes=(4,), silence_failure=True)
        assert plan.read_bytes() == raw
        file_ref = {"path": plan.name, "length": len(raw), "sha256": hashlib.sha256(raw).hexdigest()}
        apply = {**read, "op": "meta-marketing.plan.apply", "account": "fw",
                 "operands": {"targetAccount": "act_123", "apiVersion": "v25.0", "input": file_ref}}
        for suffix, name in (("plan.reconcile", "meta-review-typed"), ("plan reconcile", "meta-review-alias")):
            register(cli, name, {**apply, "op": "meta-marketing." + suffix}, accepted=False)
        snapshot = register(cli, "meta-apply", apply)
        saved_denials(cli, "7", apply, snapshot, "meta-marketing.plan.apply@fr")
        cli.call(*FAMILY, "plan.apply", "--account", "fw", "--grant", "plan.apply",
                 "--plan", "--snapshot", snapshot, "--step", "effect", "--read-grant", "pause.json",
                 codes=(1, 3), silence_failure=True)
        assert plan.read_bytes() == raw


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("noko", type=lambda path: Path(path).resolve(strict=True))
    parser.add_argument("--work-root", required=True, type=Path)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="meta-cli-", dir=args.work_root) as home:
        meta_cli(args.noko, Path(home).resolve())


if __name__ == "__main__":
    main()
