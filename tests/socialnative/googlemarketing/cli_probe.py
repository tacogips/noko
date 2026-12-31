#!/usr/bin/env python3
"""Exercise the integrated Google Marketing CLI and saved definition admission offline."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery import CLI, definition, fixture_fds


ADS_CASES = {
    "google-ads.accessible-customers", "google-ads.search", "google-ads.agency-search",
    "google-ads.keyword-ideas", "google-ads.campaigns.create", "google-ads.campaigns.create.validate",
    "google-ads.customers.create-client", "google-ads.manager-links.link",
    "google-ads.manager-links.link.validate", "google-ads.manager-links.lookup",
}
REMOVALS = {"campaigns", "campaign-budgets", "ad-groups", "ad-group-ads", "ad-group-criteria", "campaign-criteria"}
OPERATIONS = ADS_CASES | {f"google-ads.remove.{row}{suffix}" for row in REMOVALS for suffix in ("", ".validate")}
OPERATIONS |= {"adsense." + name for name in ("accounts", "sites", "ad-clients", "payments", "policy-issues", "report")}
OPERATIONS |= {"admob." + name for name in ("accounts", "apps", "adunits", "mediation-groups", "ad-sources",
                                            "network-report", "mediation-report", "adunits.create-native.plan")}
OPERATIONS |= {"analytics-data." + name for name in ("metadata", "run-report", "check-compatibility")}
OPERATIONS |= {"search-console." + name for name in ("sites", "search-analytics", "inspect")}


def probe(binary, driver, home):
    cli = CLI(binary, home)
    prefix = ("connector", "google-marketing")
    listing = cli.call(*prefix, "--help", "--operations")
    names = re.findall(rb"^  noko\.connector\.google-marketing\.(\S+)  ", listing, re.M)
    assert len(names) == len(OPERATIONS)
    assert {name.decode() for name in names} == OPERATIONS
    catalog = cli.call(*prefix, "catalog")
    assert b"adsense.ad-units\tReader\tplanned" in catalog
    assert b"trends.api\tNone\texcluded" in catalog
    op = "admob.adunits.create-native.plan"
    args = (*prefix, op, "--account", "local", "--grant", op, "--target-account", "pub-1",
            "--app", "sample", "--name", "offline")
    local_plan = {
        "account": "accounts/pub-1",
        "adUnit": {"adFormat": "NATIVE", "appId": "sample", "displayName": "offline"},
    }
    assert json.loads(cli.call(*args)) == local_plan
    assert json.loads(cli.call(*args, "--plan")) == local_plan
    cli.call(*args, "--apply", "a"*32, "--confirm", "a"*64, codes=(2,), silence_failure=True)
    assert json.loads(cli.call(*prefix, "health")) == {"local": "available", "remote": "unchecked"}
    cli.call(*prefix, "auth", "login", "--account", "sample", "--role", "reader", "--scope", "other", codes=(2,))
    op = "google-ads.agency-search"
    cli.call(*prefix, op, "--account", "reader", "--grant", op, "--customer-id", "123", codes=(3,))
    assert not (home / ".noko").exists()

    for leaf in ("config", "store", "project", "runs"):
        (home / leaf).mkdir(mode=0o700)
    with fixture_fds(home) as fds:
        cli = CLI(binary, home, fds)
        cli.call("workflow", "catalog", "init")
        cases = [
            ("campaign", "google-ads.campaigns.create", "ads-writer",
             {"customerId": "123", "name": "pause", "budgetMicros": 1250000}, True),
            ("report", "analytics-data.run-report", "data",
             {"property": "123", "requestJson": {"metrics": [{"name": "activeUsers"}]}}, True),
            ("wrong-budget", "google-ads.campaigns.create", "writer",
             {"customerId": "123", "name": "pause", "budgetMicros": 500000001}, False),
            ("wrong-json", "analytics-data.run-report", "data",
             {"property": "123", "requestJson": "printed object"}, False),
            ("extra", "google-ads.agency-search", "reader", {"customerId": "123", "extra": "bad"}, False),
            ("local", "admob.adunits.create-native.plan", "local", {"targetAccount": "pub-1", "app": "app", "name": "ad"}, False),
        ]
        for name, op, alias, operands, good in cases:
            source = definition(name, {"op": "google-marketing." + op, "version": 1,
                                       "account": alias, "operands": operands})
            path = home / "project" / (name + ".json")
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as output:
                json.dump(source, output)
            result = cli.call("workflow", "register", path.name, "--output", "json", codes=(0,) if good else (1,))
            if good:
                assert json.loads(result)["id"] == name
        assert not (home / ".noko").exists()
        (home / ".noko").mkdir(mode=0o700)
        (home / ".noko" / "nokoapp").mkdir(mode=0o700)
        subprocess.run([driver, home, "-", "1", "none", "seed-native"], check=True, timeout=15, cwd=home,
                       env={"HOME": str(home), "TMPDIR": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C"})
        snapshot = json.loads(cli.call("workflow", "catalog", "show", "campaign"))["snapshot"]
        op = "google-ads.campaigns.create"
        preview = (*prefix, op, "--account", "ads-writer", "--grant", op, "--snapshot", snapshot,
                   "--step", "effect", "--plan", "--allow-paid", "--related-grant", op + "@writer-dev")
        # The stored step chooses the exact profile. Invalid account aliases and
        # operand overrides are refused before any endpoint can be reached.
        cli.call(*preview, "--customer-id", "456", codes=(2,))
        assert not (home / ".noko" / "nokoapp" / "googlemarketing").exists()
        admitted = json.loads(cli.call(*preview))
        assert admitted["budgetMicros"] == "1250000" and admitted["paid"] is True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("noko", type=Path)
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="googlemarketing-cli-", dir=args.work_root.resolve()) as home:
        probe(args.noko.resolve(strict=True), args.driver.resolve(strict=True), Path(home).resolve())


if __name__ == "__main__":
    main()
