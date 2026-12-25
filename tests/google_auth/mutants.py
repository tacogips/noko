"""Mutation controls for Google sign-in: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

import check
import evidence

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "state_unchecked": {"wrong_state": "wrong_state/other-state/accepted"},
    "store_blind": {
        "two_sign_ins": "two_sign_ins/second/overwrote",
        "reverse_order_sign_ins": "reverse_order_sign_ins/late-window/overwrote",
        "unidentified_records": "unidentified_records/consent/overwrote",
    },
    "scopes_requested": {"partial_grant": "partial_grant/docs-refused/stored-as-asked"},
    "network_rejects": {"refresh_outcomes": "refresh_outcomes/closed/rejected"},
    "revoke_forgets": {"revoke_unreachable": "revoke_unreachable/503/revoked"},
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_cli"]


def secrecy_stub():
    """A record, revoked token or token digest that differs by one byte fails the
    case with its label only, in the traceback and the report too; equal ones
    pass. No process, file or socket is used."""
    login = "0123456789abcdef0123456789abcdef"
    identified = (f"noko-credential 2\nlogin {login}\naccess canary-access-0\n"
                  "refresh canary-refresh-0\nend\n")
    unidentified = check.first_format(identified, "a")
    digest = hashlib.sha256(b"canary-access-2").hexdigest()
    other = hashlib.sha256(b"canary-access-3").hexdigest()
    hidden = ("canary", "noko-credential", login, digest, other)

    class Stored:
        def __init__(self, data):
            self.data = data

        def read_bytes(self):
            return self.data

    class Absent:
        def __truediv__(self, name):
            return self

        def exists(self):
            return False

    class Stub:
        def __init__(self, kept=b"", token="canary-refresh-0", digests=()):
            self.kept, self.digests, self.dir = kept, digests, Absent()
            body = urlencode(check.REFRESH_FORM if digests else {"token": token}).encode()
            self.google = type("Wire", (), {"requests": [{"body": body}]})()

        def record_path(self, account):
            return Stored(self.kept)

        def put(self, scopes, **values):
            pass

        def start(self, operation, **values):
            self.started = getattr(self, "started", 0) + 1
            return self.started - 1

        def finish(self, process):
            return json.dumps({"status": "Ok", "access_sha": self.digests[process]}), b""

    def refused(c, account, replacement, **values):
        return '{"error":{"code":"AUTH_REQUIRED","message":"refused"}}\n'

    def revoke_identified(c):
        check.revoke_leaves(c, "old", identified, "revoke")

    def revoke_unidentified(c):
        check.revoke_leaves(c, "old", unidentified, "revoke")

    def token_site(c):
        check.revoked_token(c)

    def refresh_site(c):
        check.one_refresh(c)

    def passes(case, **values):
        evidence.expect("equal values", evidence.run([case], lambda name: Stub(**values), lambda *_, **__: None), {})

    def fails(case, label, **values):
        failed = evidence.run([case], lambda name: Stub(**values), lambda *_, **__: None)
        failure = failed.get(case.__name__)
        if (not failure or (failure.phase, failure.observation) != ("case", None)
                or not failure.trace.rstrip().endswith("Mismatch: " + label)):
            raise RuntimeError(f"secrecy stub: {case.__name__} did not fail at {label}")
        printed = io.StringIO()
        try:
            with contextlib.redirect_stdout(printed):
                evidence.report(failed, 1)
        except SystemExit as e:
            if e.code != 1:
                raise RuntimeError(f"secrecy stub: the report ended with {e.code}")
        for part in hidden:
            if part in failure.trace or part in printed.getvalue():
                raise RuntimeError(f"secrecy stub: {case.__name__} shows a secret value")

    real, check.revoke_while_replaced = check.revoke_while_replaced, refused
    try:
        for case, record, token in ((revoke_identified, identified, "canary-refresh-0"),
                                    (revoke_unidentified, unidentified, "canary-refresh-a")):
            passes(case, kept=record.encode())
            fails(case, "revoke: record", kept=record.replace(token, token[:-1] + "z").encode())
            fails(case, "revoke: record", kept=record[:-1].encode() + b"\r")
        passes(token_site)
        fails(token_site, "token", token="canary-refresh-1")
        passes(refresh_site, digests=[digest] * 6)
        fails(refresh_site, "one token", digests=[digest] * 5 + [other])
    finally:
        check.revoke_while_replaced = real


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GOOGLE_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/google_auth/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    evidence.self_test()
    secrecy_stub()
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES)

    evidence.expect("none, before", run("", "clean-before"), {})
    for name, expected in MUTANTS.items():
        evidence.expect(name, run(name, name), expected)
        print(f"mutant {name} observed in {sorted(expected)} only", flush=True)
    evidence.expect("none, after", run("", "clean-after"), {})


if __name__ == "__main__":
    main()
