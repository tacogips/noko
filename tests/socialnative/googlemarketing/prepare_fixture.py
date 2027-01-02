"""Synthetic owner decisions and an independent v1 packet fixture."""
import json
import os


ISSUER = "https://accounts.google.com"
SCOPE = "https://www.googleapis.com/auth/adwords"
ROLE = "google-ads:reader"
RIGHT = "google-ads.agency-search"
SUBJECT = "synthetic-prepare-subject"
CLIENT = "synthetic-prepare-client"
CLIENT_PRIVATE = "synthetic-prepare-client-private"
DEVELOPER = "synthetic-prepare-developer"
ACCESS = "synthetic-prepare-access"
REFRESH = "synthetic-prepare-refresh"
ROTATED = "synthetic-prepare-rotated"
NEXT_REFRESH = "synthetic-prepare-next-refresh"
CODE = "synthetic-prepare-code"
CANARIES = tuple(value.encode() for value in (
    "synthetic-no-echo-canary", "synthetic-prepare-", "noko.google-marketing.login.v1",
    "noko-social-policy:1:",
))


def json_bytes(value):
    return json.dumps(value, separators=(",", ":")).encode()


def decision(mode, account):
    return {
        "version": 1, "approved": True, "owner": "local", "account": account,
        "role": ROLE, "mode": mode, "issuer": ISSUER, "subject": SUBJECT,
        "client": CLIENT, "scopes": "" if mode == "developer-import" else SCOPE,
        "rights": [RIGHT], "targets": ["123"], "roots": [""],
        "limits": {"requestBytes": 262144, "responseBytes": 8388608,
                   "fileBytes": 0, "requests": 1, "seconds": 120},
    }


def client_file():
    # The production listener chooses its own port for an installed client.
    return json_bytes({"installed": {
        "auth_uri": ISSUER + "/o/oauth2/v2/auth",
        "token_uri": "https://oauth2.googleapis.com/token",
        "client_id": CLIENT, "client_secret": CLIENT_PRIVATE,
        "redirect_uris": ["http://127.0.0.1"],
    }}) + b"\n"


def import_file(expiry, access, refresh="", private=""):
    return f"{expiry}\n{access}\n{refresh}\n{private}\n".encode()


def legacy_packet(approval, credential):
    # Independent golden for the pinned Ads reader fixture. On-disk indices
    # are Ads_Reader=11, Google_Ads=8, Bearer=1, App_Secret=4 and Agency_Search=3.
    mode = approval["mode"]
    fields = (
        11, 8, 4 if mode == "developer-import" else 1,
        *(approval[key] for key in ("account", "owner", "issuer", "subject", "client", "scopes")),
        *(approval["limits"][key] for key in ("requestBytes", "responseBytes", "fileBytes", "requests", "seconds")),
        1, 3, RIGHT, 1, "123", 1, "",
    )
    policy = b"noko-social-policy:1:"
    for value in fields:
        field = str(value).encode()
        policy += str(len(field)).encode() + b":" + field
    header = f"noko.google-marketing.login.v1\n{'pkce' if mode == 'pkce' else 'import'}\n{len(policy)}\n"
    return header.encode() + policy + b"\n" + credential


def write_private(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as output:
        output.write(data)


def assert_private_output(stdout, stderr):
    assert all(value not in stdout and value not in stderr for value in CANARIES), (
        "private fixture material appeared in command output"
    )
