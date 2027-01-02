"""Synthetic, self-generated PKI for the loopback TLS fixture.

Builds two independent throwaway CAs and four leaf certificates with the
operating system's `openssl` tool, entirely inside one private directory:

    good       signed by the harness CA, SAN = DOMAIN, currently valid
    wrong_san  signed by the harness CA, SAN = WRONG_DOMAIN (CN = DOMAIN)
    expired    signed by the harness CA, SAN = DOMAIN, validity ended
    unknown_ca signed by a second CA the harness never trusts, SAN = DOMAIN

Only `ca.pem` is ever handed to a client under test, and only through the
harness trust object. Nothing here installs trust, edits a trust store, reads
user configuration or touches the network. All names are synthetic names under
the reserved `.test` top level domain.
"""

from __future__ import annotations

import datetime
import os
import pathlib
import re
import subprocess

DOMAIN = "api.fixture.test"
WRONG_DOMAIN = "wrong.fixture.test"
REDIRECT_DOMAIN = "redirect.fixture.test"

LEAF_NAMES = ("good", "wrong_san", "expired", "unknown_ca")

OPENSSL_TIMEOUT_S = 20
CA_VALID_DAYS = 3
HOUR = datetime.timedelta(hours=1)
DAY = datetime.timedelta(days=1)

# (issuer, subject alternative name, not-before offset, not-after offset). A
# SAN of None means the PKI's domain (`Pki.generate(..., domain=...)`).
LEAF_PLAN = {
    "good": ("root", None, -HOUR, DAY),
    "wrong_san": ("root", WRONG_DOMAIN, -HOUR, DAY),
    "expired": ("root", None, -3 * DAY, -DAY),
    "unknown_ca": ("other", None, -HOUR, DAY),
}

# Characters allowed in the private directory path. It is written into an
# openssl configuration file, so config metacharacters are refused outright.
SAFE_PATH = re.compile(r"[A-Za-z0-9_./ +@=,:~-]+\Z")
# A leaf domain is written into an openssl extension file: letters, digits, dots
# and dashes only.
DOMAIN_SHAPE = re.compile(r"[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?\Z")


class PkiError(Exception):
    """A generation step failed. Carries the step name only, never tool output."""


def _find_openssl(explicit):
    if explicit:
        return str(explicit)
    for candidate in ("/usr/bin/openssl",):
        if os.access(candidate, os.X_OK):
            return candidate
    raise PkiError("openssl_unavailable")


def _ca_config(directory, common_name):
    return (
        "[ca]\n"
        "default_ca = CA_default\n"
        "[CA_default]\n"
        f"dir = {directory}\n"
        "database = $dir/index.txt\n"
        "new_certs_dir = $dir/newcerts\n"
        "serial = $dir/serial\n"
        "private_key = $dir/ca.key\n"
        "certificate = $dir/ca.pem\n"
        "default_md = sha256\n"
        "policy = policy_any\n"
        "unique_subject = no\n"
        "email_in_dn = no\n"
        "copy_extensions = none\n"
        "[policy_any]\n"
        "commonName = supplied\n"
        "[req]\n"
        "distinguished_name = req_dn\n"
        "prompt = no\n"
        "[req_dn]\n"
        f"CN = {common_name}\n"
        "[v3_ca]\n"
        "basicConstraints = critical,CA:TRUE,pathlen:0\n"
        "keyUsage = critical,keyCertSign,cRLSign\n"
        "subjectKeyIdentifier = hash\n"
    )


def _leaf_extensions(san):
    return (
        "[leaf_ext]\n"
        "basicConstraints = critical,CA:FALSE\n"
        "keyUsage = critical,digitalSignature\n"
        "extendedKeyUsage = serverAuth\n"
        f"subjectAltName = DNS:{san}\n"
        "subjectKeyIdentifier = hash\n"
        "authorityKeyIdentifier = keyid\n"
    )


def _stamp(moment):
    return moment.strftime("%y%m%d%H%M%SZ")


class Pki:
    """Paths of one generated PKI. Use `generate` or `open`."""

    def __init__(self, root, domain=DOMAIN):
        self.root = pathlib.Path(root)
        self.domain = domain
        self.ca_pem = self.root / "ca.pem"
        self.other_ca_pem = self.root / "other-ca.pem"
        self.leaves = {name: (self.root / f"{name}.pem", self.root / f"{name}.key") for name in LEAF_NAMES}

    @classmethod
    def open(cls, root, domain=DOMAIN):
        """Reuse a PKI made earlier by `generate`; every file must exist."""
        pki = cls(root, domain)
        needed = [pki.ca_pem, pki.other_ca_pem]
        for cert, key in pki.leaves.values():
            needed.extend((cert, key))
        for path in needed:
            if not path.is_file():
                raise PkiError("pki_incomplete")
        return pki

    @classmethod
    def generate(cls, parent, openssl=None, domain=DOMAIN):
        """Create `<parent>/pki` (which must not exist) and fill it."""
        if not isinstance(domain, str) or not DOMAIN_SHAPE.match(domain):
            raise PkiError("bad_domain")
        parent = pathlib.Path(parent).resolve()
        if not parent.is_dir():
            raise PkiError("parent_missing")
        root = parent / "pki"
        if not SAFE_PATH.match(str(root)):
            raise PkiError("unsafe_path")
        try:
            root.mkdir(mode=0o700)
        except FileExistsError:
            raise PkiError("pki_exists") from None
        os.chmod(root, 0o700)
        _Builder(root, _find_openssl(openssl), domain).build()
        return cls.open(root, domain)


class _Builder:
    def __init__(self, root, openssl, domain=DOMAIN):
        self.root = root
        self.openssl = openssl
        self.domain = domain
        # No user configuration, no random seed file in a user folder.
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(root), "LC_ALL": "C"}

    def run(self, step, *args):
        try:
            result = subprocess.run(
                [self.openssl, *args],
                env=self.env,
                cwd=str(self.root),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=OPENSSL_TIMEOUT_S,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise PkiError(f"{step}:{type(exc).__name__}") from None
        if result.returncode != 0:
            raise PkiError(f"{step}:exit{result.returncode}")

    def new_key(self, step, path):
        self.run(step, "ecparam", "-genkey", "-name", "prime256v1", "-noout", "-out", str(path))
        os.chmod(path, 0o600)

    def make_ca(self, label, common_name):
        directory = self.root / label
        directory.mkdir(mode=0o700)
        (directory / "newcerts").mkdir(mode=0o700)
        (directory / "index.txt").write_text("")
        (directory / "serial").write_text("1000\n")
        config = directory / "openssl.cnf"
        config.write_text(_ca_config(directory, common_name))
        key = directory / "ca.key"
        cert = directory / "ca.pem"
        self.new_key(f"{label}_key", key)
        self.run(
            f"{label}_cert",
            "req", "-x509", "-new", "-sha256",
            "-key", str(key),
            "-subj", f"/CN={common_name}",
            "-days", str(CA_VALID_DAYS),
            "-config", str(config),
            "-extensions", "v3_ca",
            "-out", str(cert),
        )
        return directory

    def make_leaf(self, name, issuer_dir, san, not_before, not_after):
        key = self.root / f"{name}.key"
        csr = self.root / f"{name}.csr"
        cert = self.root / f"{name}.pem"
        ext = self.root / f"{name}.ext"
        config = issuer_dir / "openssl.cnf"
        ext.write_text(_leaf_extensions(san))
        self.new_key(f"{name}_key", key)
        self.run(
            f"{name}_csr",
            "req", "-new", "-sha256",
            "-key", str(key),
            "-subj", f"/CN={self.domain}",
            "-config", str(config),
            "-out", str(csr),
        )
        self.run(
            f"{name}_sign",
            "ca", "-batch", "-notext", "-md", "sha256",
            "-config", str(config),
            "-extfile", str(ext),
            "-extensions", "leaf_ext",
            "-startdate", _stamp(not_before),
            "-enddate", _stamp(not_after),
            "-in", str(csr),
            "-out", str(cert),
        )

    def build(self):
        root_dir = self.make_ca("root", "Loopback Fixture Root A")
        other_dir = self.make_ca("other", "Loopback Fixture Root B")
        issuers = {"root": root_dir, "other": other_dir}
        now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
        for name in LEAF_NAMES:
            issuer, san, start, end = LEAF_PLAN[name]
            self.make_leaf(name, issuers[issuer], san or self.domain, now + start, now + end)
        for source, target in ((root_dir, "ca.pem"), (other_dir, "other-ca.pem")):
            (self.root / target).write_bytes((source / "ca.pem").read_bytes())
        # Early, fail-closed sanity: the good leaf must chain to the harness CA.
        self.run("verify_good", "verify", "-CAfile", str(self.root / "ca.pem"), str(self.root / "good.pem"))
