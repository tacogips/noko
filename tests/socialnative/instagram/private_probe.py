#!/usr/bin/env python3
"""Exercise real Instagram login, private challenge and raw webhook custody."""
import argparse
from hashlib import sha256
import hmac
import json
import os
from pathlib import Path
import pwd
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "metamarketing"))
from broker_probe import digest, frame, make_key, number, put, sign
from cli_probe import CLI, fixture_fds, register


FAMILY = ("connector", "instagram")
FACEBOOK = "https://graph.facebook.com"
INSTAGRAM = "https://graph.instagram.com"
PINS = Path("/Library/Application Support/Noko/instagram")
VERIFY = b"synthetic-private-challenge-only"
SIGNING = b"synthetic-private-webhook-only"
SECRET_PREFIX = b"synthetic-private-"
PIPE = """
import os, sys
os.dup2(0, 3)
with open(os.devnull, "rb") as stdin:
    os.dup2(stdin.fileno(), 0)
os.execv(sys.argv[1], sys.argv[1:])
"""
PROFILES = (
    ("fr", "facebook:reader", 30, 6, 1, FACEBOOK, "instagram_basic", ((5, "media.list"),)),
    ("fw", "facebook:writer", 31, 6, 1, FACEBOOK, "instagram_basic instagram_content_publish",
     ((40, "publish.create"),)),
    ("ir", "reader", 32, 5, 1, INSTAGRAM, "instagram_business_basic", ((5, "media.list"),)),
    ("iw", "writer", 33, 5, 1, INSTAGRAM, "instagram_business_basic instagram_business_content_publish",
     ((40, "publish.create"),)),
    ("up", "writer", 33, 15, 1, INSTAGRAM, "instagram_business_basic instagram_business_content_publish",
     ((41, "upload"),)),
    ("fp", "facebook:writer", 31, 15, 1, FACEBOOK, "instagram_basic instagram_content_publish",
     ((41, "upload"),)),
    ("oe", "oembed", 34, 6, 3, INSTAGRAM, "", ((15, "oembed.get"),)),
    ("wc", "webhook", 35, 5, 5, INSTAGRAM, "", ((38, "webhooks.challenge"),)),
    ("wd", "webhook", 35, 5, 5, INSTAGRAM, "", ((39, "webhooks.decode"),)),
)


def encode_policy(profile, owner, inputs):
    alias, _, tier, origin, kind, issuer, scopes, rights = profile
    fields = [tier, origin, kind, alias, owner, issuer, "123", "456", scopes,
              262144, 16777216, 1048576, 1, 120, len(rights)]
    for identifier, name in rights:
        fields += [identifier, name]
    fields.extend((2, "", "123", 2, "", str(inputs)))
    result = bytearray(b"noko-social-policy:1:")
    for field in fields:
        raw = str(field).encode()
        result.extend(str(len(raw)).encode() + b":" + raw)
    return bytes(result)


def attested(tmp, key, policy, token, expires, issued=None, valid_until=None):
    t = int(time.time()) if issued is None else issued
    return sign(tmp, key, frame(b"noko.instagram.credential.v1", digest(policy), digest(token),
                                number(expires), number(t),
                                number(t + 300 if valid_until is None else valid_until)))


def check_public_key(key, expected):
    result = subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"],
                            capture_output=True, check=True, timeout=10)
    assert result.stdout == bytes.fromhex("302a300506032b6570032100") + expected


def exercise(noko, home, keys):
    app = home
    for leaf in (".noko", "nokoapp", "instagram"):
        app = app / leaf
        app.mkdir(mode=0o700)
    inputs = app / "inputs"
    imports = app / "imports"
    for path in (inputs, imports):
        path.mkdir(mode=0o700)
    credentials = app.parent / "credentials"
    custody = app.parent.stat()
    owner = f"local:{custody.st_uid}:{custody.st_dev}:{custody.st_ino}"
    signing = home / "signed-fixtures"
    signing.mkdir(mode=0o700)
    wrong_key, _ = make_key(signing, "wrong.pem")
    sandbox = home / "offline.sb"
    real_home = Path(pwd.getpwuid(os.geteuid()).pw_dir)
    rules = ["(version 1)", "(allow default)", "(deny network*)", "(deny file-write*)",
             f"(allow file-write* (subpath {json.dumps(str(home))}))",
             '(deny mach-lookup (global-name "com.apple.securityd")'
             ' (global-name "com.apple.securityd.xpc") (global-name "com.apple.secd"))']
    for path in (real_home / ".noko", real_home / "Library/Keychains", Path("/Library/Keychains")):
        rules.append(f"(deny file-read* (subpath {json.dumps(str(path))}))")
    put(sandbox, "\n".join(rules).encode())
    command = ["/usr/bin/sandbox-exec", "-f", sandbox, noko, *FAMILY]
    env = {"HOME": str(home), "PATH": os.defpath, "LC_ALL": "C",
           "TMPDIR": str(home), "TMP": str(home), "TEMP": str(home)}

    def call(*argv, codes=(0,), pipe=None):
        options = dict(cwd=home, env=env, capture_output=True, timeout=20)
        if pipe is None:
            result = subprocess.run([*command, *argv], stdin=subprocess.DEVNULL, **options)
        else:
            result = subprocess.run([sys.executable, "-c", PIPE, *command, *argv], input=pipe, **options)
        assert result.returncode in codes, (argv[:1], result.returncode)
        assert SECRET_PREFIX not in result.stdout + result.stderr
        assert len(result.stdout) <= 131072 and len(result.stderr) <= 4096
        return result.stdout

    def auth(verb, role, alias, *, codes=(0,)):
        return call("auth", verb, "--role", role, "--account", alias, codes=codes)

    def stage(alias, policy, token, expiry, certificate):
        directory = imports / alias
        directory.mkdir(mode=0o700, exist_ok=True)
        for name, content in (("policy", policy), ("access", token), ("expires-at", str(expiry).encode()),
                              ("attestation", certificate)):
            path = directory / name
            if path.exists():
                path.unlink()
            put(path, content)

    auth("status", "writer", "iw", codes=(1,))
    assert not credentials.exists()
    expiry = int(time.time()) + 600
    base = PROFILES[3]
    approved_policy = encode_policy(base, owner, inputs)
    approved_token = SECRET_PREFIX + b"iw"
    permit = attested(signing, keys / "credential.pem", approved_policy, approved_token, expiry)
    failures = (
        (approved_policy + b"x", approved_token, expiry, permit),
        (approved_policy, approved_token + b"x", expiry, permit),
        (approved_policy, approved_token, expiry + 1, permit),
        (approved_policy, approved_token, expiry,
         attested(signing, wrong_key, approved_policy, approved_token, expiry)),
        (encode_policy((*base[:3], 6, *base[4:]), owner, inputs), approved_token, expiry, permit),
        (encode_policy((*base[:2], 31, *base[3:]), owner, inputs), approved_token, expiry, permit),
        (encode_policy((*base[:6], "instagram_business_basic", base[-1]), owner, inputs),
         approved_token, expiry, permit),
        (approved_policy, approved_token, expiry, permit[:-1]),
        (approved_policy, approved_token, expiry,
         attested(signing, keys / "credential.pem", approved_policy, approved_token, expiry,
                  issued=expiry + 1, valid_until=expiry + 2)),
    )
    for policy, token, ends, certificate in failures:
        stage("iw", policy, token, ends, certificate)
        auth("login", "writer", "iw", codes=(1,))
        auth("status", "writer", "iw", codes=(1,))

    for profile in PROFILES:
        alias, role = profile[:2]
        token = VERIFY if alias == "wc" else SIGNING if alias == "wd" else SECRET_PREFIX + alias.encode()
        policy = encode_policy(profile, owner, inputs)
        certificate = attested(signing, keys / "credential.pem", policy, token, expiry)
        stage(alias, policy, token, expiry, certificate)
        auth("login", role, alias)
        assert auth("status", role, alias) == b"active\n"

    challenge_command = ("webhooks.challenge", "--account", "wc", "--grant", "webhooks.challenge",
                         "--login", "instagram", "--target-account", "123", "--mode", "subscribe")
    challenge = {"account": "wc", "login": "instagram", "targetAccount": "123", "mode": "subscribe",
                 "challenge": "opaque-challenge", "presentedToken": VERIFY.decode()}
    serialize = lambda value: json.dumps(value, separators=(",", ":")).encode()
    valid = serialize(challenge)
    assert call(*challenge_command, pipe=valid).rstrip(b"\n") == b"opaque-challenge"
    for key, value in (("account", "wd"), ("login", "facebook"), ("mode", "unsubscribe"),
                       ("targetAccount", "124"), ("presentedToken", SIGNING.decode()),
                       ("challenge", "x" * 4097), ("presentedToken", "x" * 16385)):
        assert not call(*challenge_command, pipe=serialize({**challenge, key: value}), codes=(1, 3, 4))
    for malformed in (valid[:-1], valid[:-1] + b',"account":"wc"}',
                      valid[:-1] + b',"extra":"unknown"}', valid + b" " * 131073):
        assert not call(*challenge_command, pipe=malformed, codes=(1, 3, 4))
    assert not call(*challenge_command, codes=(1, 3, 4))
    # Supply a pipe that never presents EOF. The child must exercise its own
    # deadline. The harness timeout is a failure and always reaps the child.
    with subprocess.Popen([sys.executable, "-c", PIPE, *command, *challenge_command],
                          cwd=home, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as stalled:
        try:
            stalled.stdin.write(valid)
            stalled.stdin.flush()
            assert stalled.wait(timeout=130) in (1, 3, 4)
        except subprocess.TimeoutExpired:
            stalled.kill()
            stalled.wait()
            raise
        assert not stalled.stdout.read() and SECRET_PREFIX not in stalled.stderr.read()

    body = (b'{"changes":[{"field":"story_insights","value":{"reach":7},"extra":true},'
            b'{"field":"new_type","value":[1,2],"retry":3}]}')
    file = inputs / "event.json"
    put(file, body)
    signature = "sha256=" + hmac.new(SIGNING, body, sha256).hexdigest()
    decode = ("webhooks.decode", "--account", "wd", "--grant", "webhooks.decode",
              "--login", "instagram", "--target-account", "123", "--input", file.name,
              "--body-grant", file.name, "--signature", signature)
    original = call(*decode)
    assert json.loads(original) == [
        {"field": "story_insights", "value": {"reach": 7}, "additional_fields": {"extra": True}},
        {"field": "new_type", "value": [1, 2], "additional_fields": {"retry": 3}},
    ]
    file.write_bytes(body.replace(b'"reach":7', b'"reach":8'))
    assert not call(*decode, codes=(5,))
    file.write_bytes(body)
    other = inputs / "other.json"
    file.rename(other)
    file.symlink_to(other.name)
    assert not call(*decode, codes=(1, 3, 4, 5))
    file.unlink()
    other.rename(file)
    profile = PROFILES[-1]
    policy = encode_policy(profile, owner, inputs)
    cached = app / "verified" / (digest(policy).hex() + "-" + digest(SIGNING).hex())
    saved = cached.read_bytes()
    cached.write_bytes(saved[:-1] + bytes([saved[-1] ^ 1]))
    assert not call(*decode, codes=(1, 3, 4, 5))
    cached.write_bytes(saved)
    assert len(json.loads(call(*decode))) == 2

    for leaf in ("config", "store", "project", "runs"):
        (home / leaf).mkdir(mode=0o700)
    with fixture_fds(home) as fds:
        cli = CLI(noko, home, fds)
        cli.call("workflow", "catalog", "init")
        decoded = {"op": "instagram.webhooks.decode", "version": 1, "account": "wd",
                   "operands": {"login": "instagram", "target-account": "123", "signature": signature,
                                "input": {"path": file.name, "length": len(body), "sha256": digest(body).hex()}}}
        snapshot = register(cli, "ig-decode", decoded)
        preview = (*FAMILY, "webhooks.decode", "--account", "wd", "--grant", "webhooks.decode",
                   "--plan", "--snapshot", snapshot, "--step", "effect")
        assert cli.call(*preview, "--body-grant", file.name) == original
        cli.call(*preview, "--read-grant", file.name, codes=(2,))
        launch = ("workflow", "run", "--store", str(home / "runs"), "--run-id", "1",
                  "--catalog-snapshot", snapshot, "--authorize-launch")
        right = ("--connector-grant", "instagram.webhooks.decode@wd", "--connector-body-grant", file.name)
        cli.call(*launch, *right)
        records = home / "runs" / "h-0000000000000001"
        results = {p.name: p.read_bytes() for p in records.glob("r-*")}
        assert sum(original.rstrip(b"\n") in data for data in results.values()) == 1
        cli.call("workflow", "resume", "--store", str(home / "runs"), "--run-id", "1", "--authorize-launch", *right)
        assert {p.name: p.read_bytes() for p in records.glob("r-*")} == results
    auth("logout", "webhook", "wc")
    assert not call(*challenge_command, pipe=valid, codes=(1, 3, 4))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("noko", type=lambda path: Path(path).resolve(strict=True))
    parser.add_argument("--work-root", required=True, type=Path)
    parser.add_argument("--signers", required=True, type=lambda path: Path(path).resolve(strict=True))
    args = parser.parse_args()
    assert args.signers.is_relative_to(args.work_root.resolve(strict=True))
    for name in ("credential", "features", "progress"):
        key = args.signers / f"{name}.pem"
        assert not key.is_symlink() and key.stat().st_mode & 0o077 == 0
        expected = (PINS / f"{name}.pub").read_bytes()
        assert len(expected) == 32
        check_public_key(key, expected)
    with TemporaryDirectory(prefix="ig-private-", dir=args.work_root) as root:
        exercise(args.noko, Path(root).resolve(), args.signers)


if __name__ == "__main__":
    main()
