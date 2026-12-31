"""External consumer of the native delivery command and foreground launcher."""

import argparse
import fcntl
from contextlib import ExitStack
import select
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zlib

REPO = Path(__file__).resolve().parents[3]
COMMAND = REPO / "odin/cmd/noko-desktop-delivery"
sys.path.insert(0, str(COMMAND))
from launcher_session import bundle_roles  # noqa: E402
from offline_launcher import OfflineRun  # noqa: E402

ACTIONS = (
    "Sign_Storage Sign_CLI Sign_App_Executable Sign_App Verify_Storage Verify_CLI "
    "Verify_App_Executable Verify_App Zip_App Notarize_App Staple_App Validate_App "
    "Create_DMG Sign_DMG Notarize_DMG Staple_DMG Validate_DMG Assess_DMG Checksum_DMG"
).split()
DEVELOPER = '''mode = "developer-id-plan"
identity_ref = "synthetic-identity"
team_id = "TESTTEAM01"
bundle_id = "com.tacogips.noko.app"
notary_profile = "synthetic-notary"
origin = "https://login.example.test"
application_id = "TESTTEAM01.com.tacogips.noko.app"
'''
MEMBERS = {
    "Contents": 0o755,
    "Contents/Info.plist": 0o644,
    "Contents/MacOS": 0o755,
    "Contents/MacOS/noko": 0o755,
    "Contents/MacOS/noko-app": 0o755,
    "Contents/MacOS/noko-storage": 0o755,
    "Contents/Resources": 0o755,
    "Contents/Resources/NokoAppIcon.icns": 0o644,
}


def chunk(kind, payload):
    return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload))


def fixture_icon():
    shapes = [(b"icp4", 16), (b"icp5", 32), (b"ic07", 128), (b"ic08", 256), (b"ic09", 512),
              (b"ic10", 1024), (b"ic11", 32), (b"ic12", 64), (b"ic13", 256), (b"ic14", 512)]
    resources = []
    for tag, size in shapes:
        png = (b"\x89PNG\r\n\x1a\n" +
               chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)) +
               chunk(b"IDAT", zlib.compress(bytes(1 + 3 * size) * size)) + chunk(b"IEND", b""))
        resources.append(tag + struct.pack(">I", 8 + len(png)) + png)
    payload = b"".join(resources)
    return b"icns" + struct.pack(">I", 8 + len(payload)) + payload


def observed(run, args, *, exit_code=0, **options):
    code, raw, errors = run.invoke(args, **options)
    assert code == exit_code, (args[0], code, raw, errors)
    if exit_code == 2:
        return {}, errors
    assert raw.count(b"\n") == 1 and len(raw) <= 256 * 1024, raw[:200]
    text = json.loads(raw)
    assert text["verb"] == args[0], text
    if exit_code == 0:
        assert not errors and text["status"] in ("ok", "preview"), (text, errors)
    return text, errors


def app_snapshot(path):
    result = {}
    for member in path.rglob("*"):
        st = member.lstat()
        mode = stat.S_IMODE(st.st_mode)
        assert stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode), member
        if stat.S_ISREG(st.st_mode):
            with member.open("rb") as stream:
                digest = hashlib.file_digest(stream, "sha256").hexdigest()
        else:
            digest = None
        result[member.relative_to(path).as_posix()] = (mode, digest)
    return result


def status(run):
    result, _ = observed(run, ["status"])
    return result


def grant_apply(run, argv, **options):
    preview, _ = observed(run, argv, **options)
    assert preview["status"] == "preview" and preview["review"]
    assert preview["changes"], preview
    reviewed = [*argv, "--apply", preview["review"]]
    refusal, _ = observed(run, reviewed, exit_code=1, **options)
    assert refusal["primary"] == "Authority", refusal
    return observed(run, reviewed, authorize=True, **options)[0], reviewed, preview


def stage(run, version, number, icon):
    args = ["build", "--version", version, "--build-number", str(number)]
    denied, _ = observed(run, args, exit_code=1)
    assert denied["primary"] == "Authority", denied
    build, _ = observed(run, args, authorize=True)
    staged, _ = observed(run, ["stage", "--build", build["build_pin"]], authorize=True)
    pin = staged["bundle_pin"]
    box = run.path / "workspace" / ("stage-" + pin.split(":")[0])
    app = box / "Noko.app"
    observed_bundle, _ = observed(run, ["inspect", "--bundle", pin])
    assert observed_bundle["tree_digest"] == staged["tree_digest"]
    assert observed_bundle["version"] == version and observed_bundle["build_number"] == number
    members = app_snapshot(app)
    assert {key: entry[0] for key, entry in members.items()} == MEMBERS, members
    assert (app / "Contents/Resources/NokoAppIcon.icns").read_bytes() == icon
    plist = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    assert plist["CFBundleShortVersionString"] == version
    assert plist["CFBundleVersion"] == str(number)
    assert plist["CFBundleIdentifier"] == "com.tacogips.noko.app"
    assert plist["LSMinimumSystemVersion"] == "14.0"
    assert not (app / "bundle.record").exists()
    record = (box / "bundle.record").read_bytes()
    assert hashlib.sha256(record).hexdigest() == pin.split(":")[1]
    # Feed the untouched native stage record and pin into the managed pre-exec decoder.
    expected_roles = {}
    for role, leaf in enumerate(("noko-app", "noko", "noko-storage")):
        relative = "Contents/MacOS/" + leaf
        expected_roles[role] = ((app / relative).stat().st_size, bytes.fromhex(members[relative][1]))
    assert bundle_roles(record, pin) == expected_roles
    for leaf in ("noko", "noko-app", "noko-storage"):
        with (app / "Contents/MacOS" / leaf).open("rb") as image:
            assert struct.unpack("<III", image.read(12)) == (0xFEEDFACF, 0x0100000C, 0)
    return pin, app, members


def package(run, pin):
    run.put_input("plain.toml", b'mode = "unprovisioned"\n')
    run.put_input("plan.toml", DEVELOPER.encode())
    run.put_input("invalid.toml", (DEVELOPER + 'identity_ref = "hidden-duplicate"\n').encode())
    link = run.path / "workspace" / "alias.toml"
    link.symlink_to("plan.toml")
    fifo = run.path / "workspace" / "fifo.toml"
    os.mkfifo(fifo, 0o600)
    args = ["package", "--bundle", pin]
    raw = args + ["--dry-run", "--signing", "plan.toml"]
    plan, _ = observed(run, raw)
    repeated, _ = observed(run, args + ["--signing", "plan.toml"], dry_setting="1")
    assert repeated == plan
    assert plan["provisioning"] == "plan-only" and not plan["passkeys_available"]
    body = plan["plan"]
    assert [action["action"] for action in body["actions"]] == ACTIONS
    assert all(action["status"] == "pending" for action in body["actions"])
    assert len([action for action in body["actions"] if action["tool"] == "Notarytool"]) == 2
    assert plistlib.loads(body["entitlements"].encode()) == {
        "com.apple.developer.associated-domains": ["webcredentials:login.example.test"],
    }
    assert "noko-app-" in body["artifact"] and body["artifact"].endswith("-darwin-arm64.dmg")
    assert body["cask"].startswith("=begin\n") and body["cask"].endswith("=end\n")
    assert "<final-dmg-sha256>" in body["cask"]
    assert "synthetic-identity" not in json.dumps(plan) and "synthetic-notary" not in json.dumps(plan)
    plain, _ = observed(run, args + ["--dry-run", "--signing", "plain.toml"])
    assert plain["provisioning"] == "unprovisioned" and not plain["plan"]["entitlements"]
    for invalid in ("invalid.toml", "alias.toml", "fifo.toml"):
        _, error = observed(run, args + ["--dry-run", "--signing", invalid], exit_code=1)
        assert invalid.encode() not in error and b"hidden-duplicate" not in error
    observed(run, raw, dry_setting="", exit_code=2)
    observed(run, args + ["--signing", "plan.toml"], exit_code=2)
    assert not list((run.path / "workspace").glob("*.dmg"))


def import_storage():
    path = REPO / "tests/storage_soko/local/run.py"
    sys.path.insert(0, str(path.parent))
    spec = importlib.util.spec_from_file_location("desktop_storage_consumer", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def product_help(run, app, version, poison):
    env = run.env | {"PATH": str(poison)}
    binaries = app / "Contents/MacOS"
    for name, option, code, wanted in (
        ("noko", "--version", 0, f"noko {version} (odin)\n"),
        ("noko-app", "--help", 0, "usage: noko-app [--help]\n"),
        ("noko-app", "--invalid-delivery-probe", 2, "usage: noko-app [--help]\n"),
    ):
        result = subprocess.run([binaries / name, option], env=env, capture_output=True,
                                timeout=20, cwd=run.path / "scratch", check=False)
        assert result.returncode == code, result
        assert (result.stdout if code == 0 else result.stderr).decode() == wanted, result


def sibling_probe(run, relocated, consumer):
    binary = relocated / "Contents/MacOS"
    probe = binary / "sibling-probe"
    shutil.copyfile(consumer, probe)
    probe.chmod(0o755)
    cli = binary / "noko"
    replacement = binary / "noko-replacement"
    shutil.copyfile(cli, replacement)
    replacement.chmod(0o755)
    assert cli.stat().st_ino != replacement.stat().st_ino
    with subprocess.Popen([probe], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=run.env,
                          cwd=run.path / "scratch") as child:
        try:
            readable, _, _ = select.select([child.stdout], [], [], 20)
            assert readable and child.stdout.read(1) == b"R", "sibling resolution failed"
            replacement.replace(cli)
            remaining, errors = child.communicate(b"C", timeout=20)
            assert child.returncode == 0 and not remaining and not errors, (child.returncode, errors)
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate()


def full_run(run, setup):
    storage = import_storage()
    run.configure_build(setup.source, setup.toolchain, setup.source_digest, setup.toolchain_digest,
                        setup.revision, fixture_versions=True)
    icon = fixture_icon()
    run.review_icon(icon, hashlib.sha256(icon).hexdigest())
    poison = run.path / "scratch" / "recording decoys"
    poison.mkdir()
    marker = poison / "started"
    for name in ("noko", "noko-storage", "codesign", "notarytool", "hdiutil", "security", "xcrun"):
        decoy = poison / name
        decoy.write_text('#!/bin/sh\nprintf "started" > "${0%/*}/started"\nexit 99\n')
        decoy.chmod(0o755)
    run.env["PATH"] = str(poison)
    profile = run.path / "home"
    (profile / "sentinel").write_bytes(b"synthetic profile")
    storage.RUN_DIR, storage.POISON = str(profile), str(poison)
    case = storage.Case("delivery")
    try:
        tree = case.tree()
        a, a_app, a_members = stage(run, "1.0.0", 1, icon)
        b, b_app, b_members = stage(run, "1.1.0", 2, icon)
        print("Accepted two untouched native stage sidecars in the managed launcher decoder", flush=True)
        package(run, a)
        for pin, app, expected in ((a, a_app, a_members), (b, b_app, b_members)):
            unexpected = app / "Contents/extra"
            unexpected.write_bytes(b"unowned")
            observed(run, ["inspect", "--bundle", pin], exit_code=1)
            unexpected.unlink()
            assert app_snapshot(app) == expected

        # Exercise relocated production dispatch and the storage worker, with
        # exactly the same private profile bytes across binary replacements.
        reloc = run.path / "scratch" / "relocated candidate" / "Noko.app"
        reloc.parent.mkdir()
        shutil.copytree(b_app, reloc)
        product_help(run, reloc, "1.1.0", poison)
        sibling_probe(run, reloc, setup.sibling_consumer)
        body = storage.blob(70_000)
        empty = status(run)
        assert not empty["current"] and not empty["previous"] and empty["sequence"] == 0
        name = run.path / "install" / "Noko.app"
        previous = run.path / "install" / ".delivery-previous"
        name.mkdir()
        sentinel = name / "unowned"
        sentinel.write_bytes(b"foreign app")
        fenced, _ = observed(run, ["status"], exit_code=1)
        assert fenced["recovery_required"] and sentinel.read_bytes() == b"foreign app"
        sentinel.unlink()
        name.rmdir()
        with ExitStack() as held:
            lock = os.open(name.parent, os.O_RDONLY | os.O_DIRECTORY)
            held.callback(os.close, lock)
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            busy, _ = observed(run, ["status"], exit_code=1)
            assert busy["primary"] == "Busy"
        assert status(run)["state"] == empty["state"]
        installed, _, first = grant_apply(run, ["install", "--bundle", a, "--expect", empty["state"]])
        assert first["changes"][0]["effect"] == "Write_Intent"
        assert installed["current"] == a and installed["sequence"] == 1
        assert status(run)["state"] == installed["state"]
        assert app_snapshot(name) == a_members
        product_help(run, name, "1.0.0", poison)
        write = storage.cli(tree, "put", storage.G(), noko=str(name / "Contents/MacOS/noko"),
                            env=run.env, key="a/blob", stdin=body)
        assert write.code == 0, write

        def profile_read(app, payload):
            cli = str(app / "Contents/MacOS/noko")
            read = storage.cli(tree, "get", storage.G(), noko=cli, env=run.env, key="a/blob")
            assert read.code == 0 and read.out == payload, read
            denied = storage.cli(tree, "get", storage.G(), noko=cli, env=run.env, key="outside/blob")
            assert denied.code != 0, denied

        profile_read(name, body)
        profile_before = app_snapshot(profile)
        profile_read(reloc, body)
        assert app_snapshot(profile) == profile_before
        upgrade_args = ["install", "--bundle", b, "--expect", installed["state"]]
        observed(run, upgrade_args, exit_code=1)
        upgraded, _, _ = grant_apply(run, upgrade_args, compatible=(a, b))
        assert upgraded["current"] == b and upgraded["previous"] == a and upgraded["sequence"] == 2
        assert app_snapshot(name) == b_members and app_snapshot(previous) == a_members
        assert status(run)["state"] == upgraded["state"]
        profile_read(name, body)
        rolled, stale, _ = grant_apply(run, ["rollback", "--previous", a, "--expect", upgraded["state"]])
        assert rolled["current"] == a and rolled["previous"] == b and rolled["sequence"] == 3
        assert app_snapshot(name) == a_members and app_snapshot(previous) == b_members
        observed(run, stale, exit_code=1, authorize=True)
        product_help(run, name, "1.0.0", poison)
        profile_read(name, body)
        assert app_snapshot(profile) == profile_before
        repeated = ["recover", "--transaction", rolled["transaction"], "--expect", rolled["state"]]
        for _ in range(2):
            recovered, _ = observed(run, repeated)
            assert recovered["state"] == rolled["state"]
        returned, _, _ = grant_apply(run, ["rollback", "--previous", b, "--expect", rolled["state"]])
        assert returned["current"] == b and returned["previous"] == a
        removed, _, _ = grant_apply(run, ["uninstall", "--expect", returned["state"]])
        assert not removed["current"] and not removed["previous"] and removed["sequence"] == 5
        for _ in range(2):
            assert status(run)["state"] == removed["state"]
        assert not name.exists() and not previous.exists()
        assert app_snapshot(profile) == profile_before
        assert not marker.exists()
    finally:
        case.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--command", type=Path, required=True)
    parser.add_argument("--build-root", type=Path, required=True)
    parser.add_argument("--source", type=Path)
    parser.add_argument("--toolchain", type=Path)
    parser.add_argument("--source-digest")
    parser.add_argument("--toolchain-digest")
    parser.add_argument("--revision")
    parser.add_argument("--sibling-consumer", type=Path)
    parser.add_argument("--status-only", action="store_true")
    args = parser.parse_args()
    if not args.status_only and not all((args.source, args.toolchain, args.source_digest,
                                        args.toolchain_digest, args.revision, args.sibling_consumer)):
        parser.error("full coverage requires independently reviewed offline build inputs")
    box = Path(tempfile.mkdtemp(prefix="command consumer ", dir=args.build_root))
    with OfflineRun(args.command, box) as run:
        print(f"Private fixture retained at {run.path}", flush=True)
        if args.status_only:
            one, two = status(run), status(run)
            assert one == two and one["state"] and one["sequence"] == 0
            assert not list((run.path / "install").iterdir())
        else:
            full_run(run, args)


if __name__ == "__main__":
    main()
