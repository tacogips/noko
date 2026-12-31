"""Exercise shipped native social discovery, CLI parsing and catalog registration offline."""
import argparse
from copy import deepcopy
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds


# Args and saved arms were authored from the reviewed design, not from help.
READS = {
    "google-analytics": ("ga_account", "ar", ["--name", "accounts/1", "--select", "displayName"],
                         {"name": "accounts/1", "select": "displayName"}),
    "google-marketing": ("google-ads.agency-search", "mr", ["--customer-id", "123"],
                         {"customerId": "123"}),
    "instagram": ("media.list", "ir", ["--account-id", "123", "--limit", "2"],
                  {"accountId": "123", "limit": 2}),
    "meta-marketing": ("ads.campaigns.list", "fr", ["--id", "123"], {"id": "123"}),
    "thread": ("me", "tr", ["--fields", "id,username"], {"fields": "id,username"}),
    "tiktok-business": ("campaigns.list", "br", ["--advertiser-id", "123", "--ids", "456"],
                        {"advertiserId": "123", "ids": ["456"]}),
    "x": ("account_me", "xr", ["--select", "id"], {"select": "id"}),
    "youtube": ("videos", "yr", ["--part", "snippet", "--id", "firstvideo1"],
                {"part": "snippet", "id": "firstvideo1"}),
}
TIKTOK = {
    "advertisers.list", "advertisers.get", "campaigns.list", "adgroups.list", "ads.list",
    "reports.integrated", "campaigns.status.update", "adgroups.status.update", "ads.status.update",
}
REQUIRED = {
    "x": {"account_me", "posts", "search_posts", "following_timeline", "collect",
          "create_post", "reply_to_post", "quote_post", "delete_post", "repost_post", "unrepost_post",
          "bookmark_post", "remove_bookmark", "like_post", "unlike_post", "follow_user", "unfollow_user",
          "mute_user", "unmute_user", "hide_reply", "append_media_upload", "append_chat_media_upload"},
    "youtube": {"subscriptions", "videos", "channels", "playlist-items", "captions", "collect",
                "video-privacy", "caption-upload", "video-upload"},
    "thread": {"me", "posts", "post", "replies", "conversation", "mentions", "insights", "user-insights",
               "publishing-limit", "container-status", "keyword-search", "location-search", "location",
               "oembed", "profile-lookup", "profile-posts", "pending-replies", "ghost-posts", "reposts",
               "token-debug", "create", "publish", "repost", "delete", "hide-reply", "unhide-reply",
               "approve-reply", "ignore-reply"},
    "instagram": {"accounts.pages", "accounts.instagram", "accounts.business-discovery", "account.get",
                  "media.list", "media.get", "stories", "live-media", "tagged-media", "publishing-limit",
                  "comments.list", "comments.get", "insights.account", "insights.media", "oembed.get",
                  "webhooks.challenge", "publish.create", "publish.upload", "publish.publish",
                  "moderate.reply", "moderate.hide", "moderate.delete", "send.message", "send.quick-replies"},
    "google-marketing": {"google-ads.accessible-customers", "google-ads.search", "google-ads.agency-search",
                         "google-ads.keyword-ideas", "adsense.accounts", "adsense.sites", "adsense.ad-clients",
                         "adsense.payments", "adsense.policy-issues", "adsense.report", "admob.apps",
                         "analytics-data.run-report", "analytics-data.check-compatibility",
                         "search-console.sites", "search-console.search-analytics", "search-console.inspect"},
    "meta-marketing": {"graph.get", "graph.collect", "graph.delete", "ads.insights.read",
                       "ads.campaigns.delete", "ads.ad-sets.delete", "ads.ads.delete", "ads.ad-creatives.delete"}
    | {f"ads.{resource}.{verb}" for resource in ("ad-accounts", "campaigns", "ad-sets", "ads", "ad-creatives")
       for verb in ("list", "get")},
}
TIKTOK_CHANGE = {
    "op": "tiktok-business.campaigns.status.update", "version": 1, "account": "bw",
    "operands": {"advertiserId": "123", "resourceId": "456", "resourceFamily": "MANUAL", "status": "DISABLE"},
}
HELP_ID = re.compile(rb"^  (noko\.\S+)  ", re.MULTILINE)
LEGACY = ("wrike", "resend", "google-document-ocr")
CANARY = "synthetic-no-echo-canary"


def local_name(root):
    words = re.sub(r"([A-Z])([A-Z][a-z])", r"\1_\2", root)
    return re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", words).lower()


class CLI:
    def __init__(self, binary, home, fds=()):
        self.binary = binary
        self.home = home
        self.fds = fds

    def call(self, *argv, codes=(0,), closed_output=False, silence_failure=False):
        env = {
            "HOME": str(self.home), "PATH": "/usr/bin:/bin", "LC_ALL": "C",
            "TMPDIR": str(self.home), "TMP": str(self.home), "TEMP": str(self.home),
        }
        if self.fds:
            fd_env(env, self.fds)
        rules = ["(version 1)", "(allow default)", "(deny network*)", "(deny file-write*)"]
        real_account = Path(pwd.getpwuid(os.geteuid()).pw_dir)
        for path in (real_account / ".noko", real_account / "Library/Keychains", Path("/Library/Keychains")):
            rules.append(f"(deny file-read* (subpath {json.dumps(str(path))}))")
        rules.append('(deny mach-lookup (global-name "com.apple.securityd")'
                     ' (global-name "com.apple.securityd.xpc") (global-name "com.apple.secd"))')
        if self.fds:
            rules.append(f"(allow file-write* (subpath {json.dumps(str(self.home))}))")
        else:
            rules.append(f"(deny file-read* (subpath {json.dumps(str(self.home / '.noko'))}))")
        command = ["/usr/bin/sandbox-exec", "-p", "\n".join(rules), self.binary, *argv]
        if closed_output:
            read_end, write_end = os.pipe()
            os.close(read_end)
            with os.fdopen(write_end, "wb") as output:
                proc = subprocess.run(command, cwd=self.home, env=env, pass_fds=self.fds,
                                      stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.PIPE,
                                      timeout=30, check=False)
        else:
            proc = subprocess.run(command, cwd=self.home, env=env, pass_fds=self.fds,
                                  stdin=subprocess.DEVNULL, capture_output=True, timeout=30, check=False)
        assert proc.returncode in codes, (argv, proc.returncode, proc.stdout, proc.stderr)
        assert CANARY.encode() not in (proc.stdout or b"") + proc.stderr, argv
        if proc.returncode == 0:
            assert not proc.stderr, (argv, proc.stderr)
        else:
            assert not proc.stdout and (proc.stderr or silence_failure), (argv, proc.stdout, proc.stderr)
        return proc.stdout


def check_discovery(cli, inventory, baseline):
    root = cli.call("--help")
    root_ids = HELP_ID.findall(root)
    assert len(root_ids) == len(set(root_ids)) == 181
    if baseline:
        assert root == baseline.call("--help")
        assert cli.call("connector", "list") == baseline.call("connector", "list")
    legacy_ids = []
    for family in LEGACY:
        listing = cli.call("connector", family, "--help", "--operations")
        legacy_ids.extend(HELP_ID.findall(listing))
        if baseline:
            assert listing == baseline.call("connector", family, "--help", "--operations")
    assert len(legacy_ids) == len(set(legacy_ids)) == 36

    analytics = json.loads(Path(__file__).with_name("analytics_roots.json").read_text())
    analytics_expected = {local_name(name) for name in analytics["executable"]}
    analytics_refused = {local_name(name) for name in analytics["schemaOnly"]}
    assert len(analytics_expected) == 251 and len(analytics_refused) == 45
    for family, (probe, account, operands, _) in READS.items():
        prefix = ("connector", family)
        listing = cli.call(*prefix, "--help", "--operations")
        ids = [raw.decode() for raw in HELP_ID.findall(listing)]
        stem = f"noko.connector.{family}."
        assert ids and len(ids) == len(set(ids)) and all(row.startswith(stem) for row in ids)
        assert not set(ids).intersection(row.decode() for row in root_ids + legacy_ids)
        names = [row[len(stem):] for row in ids]
        assert probe in names
        missing = REQUIRED.get(family, set()).difference(names)
        assert not missing, (family, missing)
        if family == "tiktok-business":
            assert set(names) == TIKTOK
        if family == "google-analytics":
            assert set(names) == analytics_expected
        if inventory is not None:
            assert set(names) == set(inventory[family]["executable"]), family

        guide = cli.call("help", "connector", family)
        assert guide == cli.call(*prefix, "--skill")
        assert guide.startswith(f"---\nname: noko-connector-{family}\n".encode())
        assert guide.endswith(cli.call(*prefix, "--help"))
        assert f"noko connector {family} ".encode() in guide and b"--help --operations" in guide
        blocks = []
        for name, qualified in zip(names, ids):
            block = cli.call(*prefix, name, "--help", "--operation")
            assert HELP_ID.findall(block) == [qualified.encode()], name
            field_labels = ("syntax", "example", "effect", "auth", "limit", "grant", "result")
            assert all(f"    {field}:".encode() in block for field in field_labels), (name, block)
            assert re.search(rb"^    grant: +%s$" % re.escape(name.encode()), block, re.M)
            for line in block.decode().splitlines():
                if not line.startswith("    example: "):
                    continue
                example = shlex.split(line.removeprefix("    example: "))
                assert example[:4] == ["noko", *prefix, name]
                index = example.index("--grant")
                assert example[index + 1] == name
                missing = [*example[1:index], *example[index + 2:]]
                cli.call(*missing, codes=(2,))
            blocks.append(block)
        assert b"".join(blocks) == listing
        assert cli.call(*prefix, probe, "--help") == cli.call(*prefix, probe, "--help", "--operation")
        cli.call(*prefix, "--help", "--operations", closed_output=True, codes=(1,))
        cli.call(*prefix, "--help", "--operations", "--operations", codes=(2,))
        cli.call(*prefix, probe, "--help", "--operation", "--account", CANARY, codes=(2,))
        cli.call(*prefix, probe, "--apply", CANARY, "--help", codes=(2,))
        refused = {"auth.login", "not-a-row", probe.upper(), f"{family}.{probe}"}
        if family == "google-analytics":
            refused |= analytics_refused
        if inventory is not None:
            refused.update(inventory[family]["schemaOnly"])
        for name in sorted(refused):
            cli.call(*prefix, name, "--help", "--operation", codes=(2,))
            cli.call(*prefix, name, "--account", account, "--grant", name, codes=(2,))

        # Well-formed read reaches account refusal. Bad grants and extra flags
        # remain usage errors even with an unavailable private account store.
        cli.call(*prefix, probe, "--account", account, "--grant", probe, *operands, codes=(1, 3))
        cli.call(*prefix, probe, "--account", account, *operands, codes=(2,))
        cli.call(*prefix, probe, "--account", account, "--grant", "wrike.tasks.get", *operands, codes=(2,))
        cli.call(*prefix, probe, "--account", account, "--grant", probe, *operands,
                 "--account", CANARY, codes=(2,))
        cli.call(*prefix, probe, "--account", account, "--grant", probe, *operands,
                 "--url", "https://synthetic.invalid/", codes=(2,))

    # The historical Threads local command returns a URL as text. It needs
    # neither a browser nor a provider or credential store.
    intent = cli.call("connector", "thread", "intent-post", "--tag", "fixture",
                      "--text", "two words + one", "--reply-control", "mentioned_only")
    assert intent.rstrip(b"\n") == (
        b"https://www.threads.com/intent/post?text=two+words+%2B+one&tag=fixture&reply_control=mentioned_only"
    )
    assert not any(cli.home.iterdir())


def definition(name, native):
    return {
        "format": "noko-plan-2", "id": name, "entryStepId": "start",
        "nodes": [{"id": "literal", "kind": "literal", "text": "ready"},
                  {"id": "native", "kind": "native", "native": native}],
        "steps": [{"id": "start", "nodeId": "literal"}, {"id": "effect", "nodeId": "native"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "effect"}}],
    }


def check_workflow(binary, home):
    for key in ("config", "store", "project", "runs"):
        (home / key).mkdir(mode=0o700)
    with fixture_fds(home) as fds:
        cli = CLI(binary, home, fds)
        cli.call("workflow", "catalog", "init")

        def register(name, native, ok=True, duplicate=False, plan=None):
            data = json.dumps(plan or definition(name, native), separators=(",", ":")).encode()
            if duplicate:
                data = data.replace(b'"version":1', b'"version":1,"version":1', 1)
            fd = os.open(home / "project" / (name + ".json"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as target:
                target.write(data)
            result = cli.call("workflow", "register", name + ".json", "--output", "json",
                              codes=(0,) if ok else (1,))
            if not ok:
                cli.call("workflow", "catalog", "show", name, codes=(1,))
                return None
            result = json.loads(result)
            assert result["id"] == name
            snapshot = json.loads(cli.call("workflow", "catalog", "show", name))["snapshot"]
            assert cli.call("workflow", "catalog", "export", name, snapshot) == data
            return snapshot

        natives = [{"op": f"{family}.{op}", "version": 1, "account": account, "operands": values}
                   for family, (op, account, _, values) in READS.items()]
        for index, native in enumerate(natives + [TIKTOK_CHANGE], 1):
            snapshot = register(f"native-{index}", native)
            foreign = natives[index % len(natives)]
            register(f"arm-{index}", {**native, "operands": foreign["operands"]}, ok=False)
            register(f"version-{index}", {**native, "version": 2}, ok=False)
            register(f"duplicate-{index}", native, ok=False, duplicate=True)
            plan = deepcopy(definition(f"unused-{index}", native))
            plan["nodes"].append({"id": "unused", "kind": "native", "native": foreign})
            register(f"unused-{index}", native, ok=False, plan=plan)
            launch = ("workflow", "run", "--store", str(home / "runs"), "--run-id", str(index),
                      "--catalog-snapshot", snapshot, "--authorize-launch")
            cli.call(*launch, codes=(1,), silence_failure=True)
            cli.call(*launch, "--connector-grant", foreign["op"] + "@" + native["account"],
                     codes=(1,), silence_failure=True)
            if native is TIKTOK_CHANGE:
                preview = ("connector", "tiktok-business", "campaigns.status.update", "--plan",
                           "--snapshot", snapshot, "--step", "effect", "--account", "bw")
                cli.call(*preview, codes=(2,))
                cli.call(*preview, "--grant", "campaigns.status.update", "--status", "ENABLE", codes=(2,))
                cli.call(*preview, "--grant", "campaigns.status.update", codes=(1, 3))
        assert not (home / ".noko").exists()


def load_inventory(path):
    inventory = json.loads(path.read_text())
    assert set(inventory) == set(READS)
    for entry in inventory.values():
        assert set(entry) == {"executable", "schemaOnly"}
        for names in entry.values():
            assert isinstance(names, list) and len(set(names)) == len(names)
        assert not set(entry["executable"]).intersection(entry["schemaOnly"])
    return inventory


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=lambda name: Path(name).resolve(strict=True))
    parser.add_argument("--baseline", type=lambda name: Path(name).resolve(strict=True),
                        help="pre-social binary for byte comparisons")
    parser.add_argument("--inventory", type=Path, help="independently authored full family inventory")
    args = parser.parse_args()
    inventory = load_inventory(args.inventory) if args.inventory else None
    with tempfile.TemporaryDirectory(prefix="social-discovery-") as scratch:
        home = Path(scratch).resolve()
        baseline = CLI(args.baseline, home) if args.baseline else None
        check_discovery(CLI(args.cli, home), inventory, baseline)
        check_workflow(args.cli, home)
    print("Native social discovery, parser and catalog probes passed offline.")


if __name__ == "__main__":
    main()
