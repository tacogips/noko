#!/usr/bin/env python3
"""Check native Instagram help, reviewed aliases and saved literals offline."""
import argparse
import hashlib
import itertools
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "metamarketing"))
from cli_probe import CLI, fixture_fds, help_parity, register, replace_flag, saved_denials


FAMILY = ("connector", "instagram")
OPERATIONS = tuple("""
account.get accounts.business-discovery accounts.instagram accounts.pages comments.get comments.list
hashtags.recent hashtags.recently-searched hashtags.search hashtags.top ice-breakers.set
insights.account insights.media live-media media.get media.list mentions.comment mentions.media
messaging.conversation.find messaging.conversations.find messaging.conversations.list
messaging.ice-breakers.get messaging.messages.get messaging.messages.list messaging.persistent-menu.get
messaging.profile.get messaging.user-profile.get moderate.delete moderate.hide moderate.reply oembed.get
persistent-menu.set publish.create publish.publish publishing-limit send.message send.quick-replies
shopping.appeal shopping.appeal-status shopping.catalogs shopping.eligibility shopping.media-children
shopping.product-tags shopping.products shopping.tags stories subscriptions.delete subscriptions.subscribe
tagged-media template.button upload webhooks.challenge webhooks.decode webhooks.subscriptions
""".split())
# Historical multiword selectors. Keep this independent of the operation table
# because some selectors abbreviate the row and the first match may be longer.
ALIASES = {
    "accounts pages": "accounts.pages",
    "accounts instagram": "accounts.instagram",
    "accounts business-discovery": "accounts.business-discovery",
    "account get": "account.get",
    "media list": "media.list", "media get": "media.get",
    "comments list": "comments.list", "comments get": "comments.get",
    "insights account": "insights.account", "insights media": "insights.media",
    "oembed get": "oembed.get",
    "hashtags search": "hashtags.search", "hashtags top": "hashtags.top",
    "hashtags recent": "hashtags.recent", "hashtags recently-searched": "hashtags.recently-searched",
    "mentions media": "mentions.media", "mentions comment": "mentions.comment",
    "shopping eligibility": "shopping.eligibility", "shopping catalogs": "shopping.catalogs",
    "shopping products": "shopping.products", "shopping product-tags": "shopping.product-tags",
    "shopping media-children": "shopping.media-children", "shopping appeal-status": "shopping.appeal-status",
    "messaging conversations list": "messaging.conversations.list",
    "messaging conversations find": "messaging.conversations.find",
    "messaging conversation find": "messaging.conversation.find",
    "messaging messages list": "messaging.messages.list", "messaging messages get": "messaging.messages.get",
    "messaging user-profile get": "messaging.user-profile.get", "messaging profile get": "messaging.profile.get",
    "messaging ice-breakers get": "messaging.ice-breakers.get",
    "messaging persistent-menu get": "messaging.persistent-menu.get",
    "webhooks subscriptions": "webhooks.subscriptions", "webhooks challenge": "webhooks.challenge",
    "webhooks decode": "webhooks.decode",
    "publish create": "publish.create", "publish publish": "publish.publish",
    "moderate reply": "moderate.reply", "moderate hide": "moderate.hide", "moderate delete": "moderate.delete",
    "send message": "send.message", "send quick-replies": "send.quick-replies",
    "template button": "template.button", "ice-breakers set": "ice-breakers.set",
    "persistent-menu set": "persistent-menu.set", "shopping tags": "shopping.tags",
    "shopping appeal": "shopping.appeal",
    "subscriptions subscribe": "subscriptions.subscribe", "subscriptions delete": "subscriptions.delete",
    "messaging get": "messaging.messages.get", "messaging messages": "messaging.messages.list",
    "messaging conversations": "messaging.conversations.list",
}


def reference(path, contents):
    return {"path": path, "length": len(contents), "sha256": hashlib.sha256(contents).hexdigest()}


def instagram_cli(noko, home):
    cli = CLI(noko, home)
    display = help_parity(cli, FAMILY, OPERATIONS)
    for alias, name in ALIASES.items():
        _, operands = display[name]
        cli.call(*FAMILY, *alias.split(), *operands, codes=(1, 3))
        cli.call(*FAMILY, *alias.split(), *replace_flag(operands, "--grant", alias), codes=(2,))
    _, upload = display["upload"]
    cli.call(*FAMILY, "upload", *upload, codes=(1, 3))
    for selector in (("publish.upload",), ("publish", "upload"), ("publish upload",)):
        cli.call(*FAMILY, *selector, "--help", "--operation", codes=(2,))
        cli.call(*FAMILY, *selector, *upload, codes=(2,))
    for grant in ("publish.upload", "publish upload", "publish.create", "publish.publish"):
        cli.call(*FAMILY, "upload", *replace_flag(upload, "--grant", grant), codes=(2,))
    explicit = (*FAMILY, "media.list", "--account", "ir", "--grant", "media.list",
                "--account-id", "123", "--limit", "2")
    cli.call(*explicit, codes=(2,))
    cli.call(*explicit, "--login", "instagram", codes=(1, 3))
    cli.call(*FAMILY, "media.list", "--account", "ir", "--grant", "media.list",
             "--target-account", "123", "--limit", "2", "--login", "instagram", codes=(1, 3))
    cli.call(*explicit, "--login", "instagram", "--target-account", "123", codes=(2,))
    assert not any(home.iterdir())

    for name in ("config", "store", "project", "runs"):
        (home / name).mkdir(mode=0o700)
    with fixture_fds(home) as fds:
        cli = CLI(noko, home, fds)
        cli.call("workflow", "catalog", "init")
        read = {"op": "instagram.media.list", "version": 1, "account": "ir"}
        spellings = ("target-account", "account-id", "accountId")
        for i, spelling in enumerate(spellings, 1):
            operands = {spelling: "123", "limit": 2}
            register(cli, f"ig-missing-login-{i}", {**read, "operands": operands}, accepted=False)
            selected = {**read, "operands": {**operands, "login": "instagram"}}
            snapshot = register(cli, f"ig-media-{i}", selected)
            saved_denials(cli, str(i), selected, snapshot, "instagram.media.list@iw")
            register(cli, f"ig-numeric-target-{i}",
                     {**read, "operands": {**selected["operands"], spelling: 123}}, accepted=False)
        for i, (left, right) in enumerate(itertools.combinations(spellings, 2), 1):
            register(cli, f"ig-double-target-{i}",
                     {**read, "operands": {"login": "instagram", left: "123", right: "123"}}, accepted=False)
            register(cli, f"ig-conflicting-target-{i}",
                     {**read, "operands": {"login": "instagram", left: "123", right: "456"}}, accepted=False)
        valid = {**read, "operands": {"login": "instagram", "accountId": "123"}}
        register(cli, "ig-escaped-target-duplicate", valid, accepted=False,
                 edit_bytes=lambda source: source.replace(
                     b'"accountId":"123"', br'"accountId":"123","account\u0049d":"123"', 1))
        register(cli, "ig-accountid-outside-media-list", {**valid, "op": "instagram.account.get"},
                 accepted=False)
        register(cli, "ig-account-get", {**valid, "op": "instagram.account.get",
                 "operands": {"login": "instagram", "target-account": "123"}})
        register(cli, "ig-wrong-arm", {**read, "operands": {"apiVersion": "v25.0", "path": "act_123"}},
                 accepted=False)
        register(cli, "ig-wrong-version", {**valid, "version": 2}, accepted=False)
        register(cli, "ig-duplicate", valid, accepted=False, duplicate=True)
        register(cli, "ig-unused", valid, accepted=False, unused=True)

        data = b'{"creation_id":"456"}'
        video = reference("video", b"abcdefgh")
        create_file = reference("create.json", b'{"media_type":"REELS","upload_type":"resumable"}')
        session = "https://rupload.facebook.com/ig-api-upload/v26.0/456"
        for i, (operation, other) in enumerate((
            ("publish.create", {"input": create_file}),
            ("upload", {"input": video, "creation-id": "456", "uri": session,
                        "offset": 0, "predecessor": "12" * 16, "upload-account": "up"}),
            ("publish.publish", {"input": reference("publish.json", data), "creation-id": "456",
                                 "predecessor": "34" * 16}),
            ("subscriptions.subscribe", {"fields": ["comments", "story_insights"]}),
            ("subscriptions.delete", {}),
            ("moderate.delete", {"comment-id": "456"}),
        ), 4):
            native = {"op": f"instagram.{operation}", "version": 1, "account": "iw",
                      "operands": {"login": "instagram", "target-account": "123", **other}}
            snapshot = register(cli, f"ig-effect-{i}", native)
            saved_denials(cli, str(i), native, snapshot, f"instagram.{operation}@ir")
            if operation == "upload":
                for j, suffix in enumerate(("publish.upload", "publish upload")):
                    register(cli, f"ig-upload-alias-{j}", {**native, "op": "instagram." + suffix},
                             accepted=False)
            preview = (*FAMILY, operation, "--account", "iw", "--grant", operation,
                       "--plan", "--snapshot", snapshot, "--step", "effect")
            cli.call(*preview, "--login", "instagram", codes=(2,))
        challenge = {**read, "op": "instagram.webhooks.challenge",
                     "operands": {"login": "instagram", "target-account": "123"}}
        register(cli, "ig-public-challenge", challenge, accepted=False)
    assert not (home / ".noko").exists()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("noko", type=lambda path: Path(path).resolve(strict=True))
    parser.add_argument("--work-root", type=Path, required=True)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="ig-cli-", dir=args.work_root) as home:
        instagram_cli(args.noko, Path(home).resolve())


if __name__ == "__main__":
    main()
