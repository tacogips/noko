"""Independently signed synthetic credential packets for the real CLI."""
from hashlib import sha256
from pathlib import Path
import time

from writer_vectors import compact


def fixture_policy():
    # Frozen v1 policy encoding. X_Reader/X/Bearer are 23/1/1.
    fields = (23, 1, 1, "attested", "local", "https://api.x.com", "9", "fixture",
              "tweet.read users.read", 262144, 1048576, 0, 10, 60, 1, 1, "account_me", 1, "", 1, "")
    return "noko-social-policy:1:" + "".join(f"{len(str(field))}:{field}" for field in fields)


def packet_digest(verb, policy, observed, expiry, cutoff, access, refresh):
    digest = sha256()
    state, generation, login = observed
    fields = (b"noko.x.private-account-attestation.v1", verb.encode(), policy.encode(),
              state, generation, login, expiry, cutoff, access.encode(), refresh.encode())
    for field in fields:
        data = field.to_bytes(8, "little") if isinstance(field, int) else field
        digest.update(len(data).to_bytes(8, "little"))
        digest.update(data)
    return digest.digest()


class Attester:
    def __init__(self, root, pin, openssl, launch):
        self.root, self.launch = root, launch
        self.executable = Path(openssl).resolve(strict=True)
        self.key = root / "synthetic-attester.pem"
        self.key.touch(mode=0o600, exist_ok=False)
        self.openssl("genpkey", "-algorithm", "ED25519", "-out", self.key)
        der = self.openssl("pkey", "-in", self.key, "-pubout", "-outform", "DER")
        prefix = bytes.fromhex("302a300506032b6570032100")
        assert len(der) == len(prefix) + 32 and der.startswith(prefix)
        pin.touch(mode=0o600, exist_ok=False)
        pin.write_bytes(der[len(prefix):])

    def openssl(self, *args):
        # macOS's system LibreSSL versions vary in Ed25519 pkeyutl support.
        # The coordinator supplies an OpenSSL executable explicitly.
        proc = self.launch(str(self.executable), args, self.root, None)
        assert proc.returncode == 0, ("fixture attester failed", args[0], proc.returncode)
        return proc.stdout

    def packet(self, verb, observed, expiry, cutoff, access, refresh):
        policy = fixture_policy()
        digest = packet_digest(verb, policy, observed, expiry, cutoff, access, refresh)
        data = self.root / "message"
        if not data.exists():
            data.touch(mode=0o600, exist_ok=False)
        data.write_bytes(digest)
        signature = self.openssl("pkeyutl", "-sign", "-rawin", "-inkey", self.key, "-in", data)
        assert len(signature) == 64
        return {"policy": policy, "access-token": access, "refresh-token": refresh,
                "expires-at": str(expiry), "valid-until": str(cutoff), "signature": signature.hex()}


def exercise_auth(cli, driver, openssl):
    app = cli.root / ".noko" / "nokoapp"
    app.parent.mkdir(mode=0o700)
    app.mkdir(mode=0o700)
    (app / "credentials").mkdir(mode=0o700)
    attester = Attester(cli.root, app / "x-attester.pub", openssl, cli.launch)
    current = int(time.time())
    absent = (0, 0, bytes(16))
    access, refresh = "synthetic-x-access-first", "synthetic-x-refresh-first"

    def auth(verb, packet=None, code=0, status=b"ok"):
        args = ("connector", "x", "auth", verb, "--role", "reader", "--account", "attested")
        got = cli.launch(cli.binary, args, cli.root, None,
                         data=None if packet is None else compact(packet).encode())
        assert got.returncode == code, ("auth exit", verb, got.returncode)
        channels = got.stdout + got.stderr
        assert b"synthetic-x" not in channels and b"signature" not in channels
        assert channels.strip() == status or channels.strip().endswith(b": " + status), (
            "unexpected auth diagnostic", verb,
        )

    def observed():
        result = cli.launch(driver, (app, "-", 1, "observe-reader", "attested"), cli.root, None)
        assert result.returncode == 0 and not result.stderr
        state, generation, login = result.stdout.decode().split()
        return int(state), int(generation), bytes.fromhex(login)

    original = attester.packet("login", absent, current + 500, current + 120, access, refresh)
    corrupt = original | {"signature": "00" * 64}
    auth("login", corrupt, code=1, status=b"conflict")
    auth("login", original)
    auth("status", status=b"active")
    first = observed()
    assert first[0] == 1 and first[1] > 0 and first[2] != bytes(16)
    auth("login", original, code=1, status=b"conflict")
    assert observed() == first
    rotation = attester.packet("refresh", first, current + 600, current + 120,
                               "synthetic-x-access-second", "synthetic-x-refresh-second")
    expired = attester.packet("refresh", first, current - 1, current + 120,
                              "synthetic-x-expired", "synthetic-x-expired-refresh")
    auth("refresh", expired, code=1, status=b"conflict")
    assert observed() == first
    auth("refresh", rotation)
    second = observed()
    assert second[0] == 1 and second[1] == first[1] + 1 and second[2] == first[2]
    auth("refresh", rotation, code=1, status=b"conflict")
    assert observed() == second
    auth("logout")
    auth("status", status=b"revoked")
