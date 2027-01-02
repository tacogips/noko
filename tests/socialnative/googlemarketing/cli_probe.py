#!/usr/bin/env python3
"""Exercise the integrated Google Marketing CLI and saved definition admission offline."""
import argparse
import json
import os
from pathlib import Path
import pwd
import re
import stat
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery import CLI, definition, fixture_fds
from prepare_fixture import (
    ACCESS, CLIENT_PRIVATE, DEVELOPER, REFRESH, ROLE, assert_private_output,
    client_file, decision, import_file, json_bytes, legacy_packet, write_private,
)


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

PREFIX = ("connector", "google-marketing")
PREPARE = (*PREFIX, "prepare-login")
READ = ("--read-grant", "approval.json", "--read-grant", "credential")
CHECK = ("--check", *READ)
CREATE = (*READ, "--create-grant", "login.packet")


def private_call(binary, home, argv, *, code=0, stdin=None, cwd=None, writable=False, auth=False):
    # Keep discovery.CLI's Seatbelt boundaries. Only custody and auth cases
    # need private writes, and only auth may read the isolated account store.
    env = {"HOME": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    env.update({name: str(home) for name in ("TMPDIR", "TMP", "TEMP")})
    rules = ["(version 1)", "(allow default)", "(deny network*)", "(deny file-write*)"]
    real = Path(pwd.getpwuid(os.geteuid()).pw_dir)
    for path in (real / ".noko", real / "Library/Keychains", Path("/Library/Keychains")):
        rules.append(f"(deny file-read* (subpath {json.dumps(str(path))}))")
    rules.append('(deny mach-lookup (global-name "com.apple.securityd")'
                 ' (global-name "com.apple.securityd.xpc") (global-name "com.apple.secd"))')
    if writable:
        rules.append(f"(allow file-write* (subpath {json.dumps(str(home))}))")
        rules.append(f"(deny file-write* (subpath {json.dumps(str(real / '.noko'))}))")
    if not auth:
        rules.append(f"(deny file-read* file-write* (subpath {json.dumps(str(home / '.noko'))}))")
    command = ["/usr/bin/sandbox-exec", "-p", "\n".join(rules), binary, *argv]
    try:
        proc = subprocess.run(command, cwd=cwd or home, env=env, stdin=stdin if stdin is not None else subprocess.DEVNULL,
                              capture_output=True, timeout=30, check=False)
    except subprocess.TimeoutExpired:
        raise AssertionError("private Google Marketing child timed out") from None
    assert_private_output(proc.stdout, proc.stderr)
    assert proc.returncode == code, ("private Google Marketing child exit", proc.returncode, code)
    if auth or not code:
        assert not proc.stderr, "unexpected private child diagnostic"
    else:
        assert not proc.stdout and proc.stderr, "expected a private preparation refusal"
    return proc.stdout


def preparation_journey(binary, home):
    home.mkdir(mode=0o700)

    def prepare(cwd, tail, *, code=0, writable=False):
        return private_call(binary, home, (*PREPARE, *tail), cwd=cwd, code=code, writable=writable)

    def auth(verb, account, *, code=0, status=b"ok\n", path=None, role=ROLE):
        argv = (*PREFIX, "auth", verb, "--account", account, "--role", role)
        if path is None:
            output = private_call(binary, home, argv, code=code, writable=True, auth=True)
        else:
            with path.open("rb") as source:
                output = private_call(binary, home, (*argv, "--no-browser"), code=code,
                                      stdin=source, writable=True, auth=True)
        assert output == status, "unexpected Google Marketing public auth status"

    help_text = prepare(home, ("--help",))
    assert prepare(home, ("-h",)) == help_text
    assert b"prepare-login" in private_call(binary, home, (*PREFIX, "auth", "--help"))
    for tail in (CHECK, CREATE):
        assert " ".join(("noko", *PREPARE, *tail)).encode() in help_text
    assert b"noko connector google-marketing auth login " in help_text
    for word in (
        b"pkce", b"bearer-import", b"developer-import", b"0700", b"0600",
        b"version", b"approved", b"owner", b"account", b"role", b"mode", b"issuer",
        b"subject", b"client", b"scopes", b"rights", b"targets", b"roots", b"limits",
        b"requestBytes", b"responseBytes", b"fileBytes", b"requests", b"seconds",
        b"offline", b"empty",
    ):
        assert word in help_text, "prepare-login help is missing a required detail"
    private_call(binary, home, (*PREFIX, "auth", "prepare", *CREATE), code=2)
    private_call(binary, home, (*PREPARE, "--help", "--operation"), code=2)
    for tail in (
        (), READ, ("--check",), ("--read-grant", "credential", "--read-grant", "approval.json", *CREATE[-2:]),
        (*READ, "--create-grant", "synthetic-no-echo-canary"), (*READ, "--create-grant", "./login.packet"),
        ("--check", "--read-grant", "./approval.json", *READ[2:]), (*READ, "--check"),
        (*CHECK, *CREATE[-2:]), (*CREATE, *CREATE[-2:]), (*CHECK, *READ[:2]),
        ("--check", "--read-grant", "approval.json", "--read-grant", "approval.json"),
        ("--check", "--read-grant=approval.json", *READ[2:]),
        ("-h", *READ), (*CHECK, "--help"),
        ("--help", "--help"),
        *((*CREATE, flag, "synthetic-no-echo-canary") for flag in (
            "--scope", "--endpoint", "--token", "--client", "--account", "--role",
            "--grant", "--related-grant", "--snapshot", "--step",
        )),
        (*CREATE, "--allow-paid"), (*CREATE, "--no-browser"),
    ):
        assert prepare(home, tail, code=2) == b""
    assert list(home.iterdir()) == [], "help or malformed preparation wrote fixture state"

    def inputs(name, approval, credential):
        cwd = home / name
        cwd.mkdir(mode=0o700)
        write_private(cwd / "approval.json", approval)
        write_private(cwd / "credential", credential)
        return cwd

    pkce = client_file()
    developer = import_file(0, DEVELOPER)
    # This date is after the fixture run, with canonical decimal and all four lines.
    bearer = import_file(4102444800, ACCESS, REFRESH, CLIENT_PRIVATE)
    packets = {}
    for mode, account, credential in (
        ("pkce", "prepared-pkce", pkce),
        ("bearer-import", "prepared-bearer", bearer),
        ("developer-import", "prepared-dev", developer),
    ):
        approval = decision(mode, account)
        encoded = json_bytes(approval)
        cwd = inputs(account, encoded, credential)
        packet = cwd / "login.packet"
        assert prepare(cwd, CHECK) == b""
        assert {p.name for p in cwd.iterdir()} == {"approval.json", "credential"}
        assert prepare(cwd, CREATE, writable=True) == b""
        info = packet.lstat()
        assert stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600
        assert info.st_nlink == 1 and info.st_uid == os.geteuid()
        expected = legacy_packet(approval, credential)
        assert packet.read_bytes() == expected, "preparation changed the reviewed v1 packet bytes"
        assert prepare(cwd, CHECK) == b""
        prepare(cwd, CREATE, code=1, writable=True)
        after = packet.lstat()
        assert (after.st_dev, after.st_ino, after.st_mtime_ns) == (info.st_dev, info.st_ino, info.st_mtime_ns)
        assert packet.read_bytes() == expected, "repeated create changed an existing packet"
        assert (cwd / "approval.json").read_bytes() == encoded
        assert (cwd / "credential").read_bytes() == credential
        assert {p.name for p in cwd.iterdir()} == {"approval.json", "credential", "login.packet"}
        packets[mode] = packet

    approved = decision("developer-import", "refused")
    occupied = inputs("occupied", json_bytes(approved), developer)
    existing = occupied / "login.packet"
    other = occupied / "other.packet"
    marker = b"synthetic-no-echo-canary"
    write_private(other, marker)
    existing.symlink_to(other.name)
    prepare(occupied, CREATE, code=1, writable=True)
    assert existing.is_symlink() and os.readlink(existing) == other.name
    assert other.read_bytes() == marker, "publication changed a symlink target"
    assert {p.name for p in occupied.iterdir()} == {"approval.json", "credential", "login.packet", "other.packet"}

    incomplete = home / "incomplete"
    incomplete.mkdir(mode=0o700)
    prepare(incomplete, CREATE, code=1, writable=True)
    write_private(incomplete / "approval.json", json_bytes(approved))
    prepare(incomplete, CHECK, code=1)
    prepare(incomplete, CREATE, code=1, writable=True)
    assert {p.name for p in incomplete.iterdir()} == {"approval.json"}

    invalid = (
        (json_bytes(dict(approved, approved=False)), developer),
        (json_bytes(dict(approved, owner="synthetic-no-echo-canary")), developer),
        (json_bytes(dict(approved, role="reader")), developer),
        (json_bytes(dict(approved, issuer="https://fixture.test")), developer),
        (json_bytes(dict(approved, subject="")), developer),
        (json_bytes(dict(approved, scopes="extra")), developer),
        (json_bytes(dict(approved, rights=["google-ads.campaigns.create"])), developer),
        (json_bytes(dict(approved, rights=["noko.connector.google-marketing.google-ads.agency-search"])), developer),
        (json_bytes(dict(approved, targets=[""])), developer),
        (json_bytes(dict(approved, targets=["*"])), developer),
        (json_bytes(dict(approved, roots=["/"])), developer),
        (json_bytes(dict(approved, limits=dict(approved["limits"], requests=0))), developer),
        (json_bytes(approved).replace(b'"version":1', b'"version":1.0'), developer),
        (b'{"version":1,' + json_bytes(approved)[1:], developer),
        (json_bytes(approved) + b"{}", developer),
        (json_bytes(approved), b"00\n" + developer[2:]),
        (json_bytes(approved), import_file(1, DEVELOPER)),
        (json_bytes(approved), import_file(0, DEVELOPER, REFRESH)),
        (json_bytes(approved), developer.replace(b"\n", b"\r\n")),
        (json_bytes(decision("bearer-import", "refused")), import_file(1, ACCESS)),
        (json_bytes(decision("pkce", "refused")), pkce.replace(b'"client_id":', b'"client_id":"bad","client_id":')),
        (json_bytes(decision("pkce", "refused")), pkce.replace(b"synthetic-prepare-client", b"foreign-client")),
        (json_bytes(decision("pkce", "refused")), pkce.replace(b"127.0.0.1", b"fixture.test")),
    )
    for i, (approval, credential) in enumerate(invalid):
        cwd = inputs(f"invalid-{i}", approval, credential)
        for tail in (CHECK, CREATE):
            prepare(cwd, tail, code=1, writable=tail == CREATE)
        assert {p.name for p in cwd.iterdir()} == {"approval.json", "credential"}

    for leaf, kind in (("approval.json", "symlink"), ("credential", "hardlink"),
                       ("credential", "fifo"), ("approval.json", "public"), (".", "public")):
        cwd = inputs(f"unsafe-{kind}-{leaf.strip('.')}", json_bytes(approved), developer)
        source = cwd / leaf
        if kind == "public":
            source.chmod(0o755 if leaf == "." else 0o644)
        else:
            moved = cwd / "original"
            source.rename(moved)
            if kind == "symlink":
                source.symlink_to(moved.name)
            elif kind == "hardlink":
                os.link(moved, source)
            else:
                os.mkfifo(source, 0o600)
        before = {p.name for p in cwd.iterdir()}
        for tail in (CHECK, CREATE):
            prepare(cwd, tail, code=1, writable=tail == CREATE)
        assert {p.name for p in cwd.iterdir()} == before
    assert not (home / ".noko").exists()

    auth("login", "prepared-pkce", path=packets["pkce"].parent / "credential", code=1, status=b"invalid\n")
    auth("status", "prepared-pkce", code=1, status=b"absent\n")
    auth("login", "other", path=packets["developer-import"], code=1, status=b"conflict\n")
    auth("login", "prepared-dev", role="google-ads:writer", path=packets["developer-import"],
         code=1, status=b"conflict\n")
    auth("status", "prepared-dev", code=1, status=b"absent\n")
    auth("login", "prepared-dev", path=packets["developer-import"])
    auth("status", "prepared-dev", status=b"active\n")
    auth("logout", "prepared-dev")
    auth("status", "prepared-dev", status=b"revoked\n")
    old = home / "legacy.packet"
    write_private(old, legacy_packet(decision("developer-import", "legacy-dev"), developer))
    auth("login", "legacy-dev", path=old)
    auth("status", "legacy-dev", status=b"active\n")
    auth("logout", "legacy-dev")
    auth("status", "legacy-dev", status=b"revoked\n")


def probe(binary, driver, home):
    preparation_journey(binary, home / "preparation")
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
