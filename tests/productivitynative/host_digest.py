"""Exercise the saved Gmail digest worker and journal using the collection fixture CLI.

Use the fixture binary built by tests/catalogparity/gmail_collection.py.
Pass a new directory for complete command logs. Only the collection seed
phase may connect to a loopback peer. The digest phase denies all network.
"""

import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import shlex
import sqlite3
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "catalogparity"))
from gmail_collection import (ACCESS, GET_FIRST, GET_M1, GMAIL, GOOGLE, PROFILE,
                              PROFILE_TARGET, Q, Journey, Pki, Server, detail,
                              endpoints, exact_requests, listed)


def sandboxed_cli(path, binary, *ports):
    policy = '(version 1) (allow default) (deny network*)'
    for port in ports:
        policy += f' (allow network-outbound (remote tcp "localhost:{port}"))'
    for name in ("com.apple.mDNSResponder", "com.apple.mDNSResponderHelper",
                 "com.apple.networkd"):
        policy += f' (deny mach-lookup (global-name "{name}"))'
    argv = ["/usr/bin/sandbox-exec", "-p", policy, str(binary)]
    path.write_text("#!/bin/sh\nexec " + shlex.join(argv) + ' "$@"\n')
    path.chmod(0o700)
    return path


def register_digest(journey, name, *, first=2, replace=False):
    plan = {
        "format": "noko-plan-2",
        "id": name,
        "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "start"},
                  {"id": "digest", "kind": "native", "native": {
            "op": "gmail.digest", "version": 1, "account": "reader",
            "operands": {"q": Q, "first": first},
        }}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "effect", "nodeId": "digest"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "effect"}}],
    }
    source = json.dumps(plan, separators=(",", ":")).encode() + b"\n"
    filename = name + ("-replacement" if replace else "") + ".json"
    path = journey.home / "project" / filename
    path.write_bytes(source)
    path.chmod(0o600)
    label = path.stem
    flags = ["--overwrite"] if replace else []
    journey.catalog(label + "-register", "register", filename, *flags)
    show = json.loads(journey.catalog(label + "-show", "catalog", "show", name))
    assert show["revision"] == hashlib.sha256(source).hexdigest()
    return show["snapshot"]


def direct_digest(journey, database):
    # The standalone command uses its own database directory. Supply an exact
    # SQL snapshot in the fixture HOME to compare the normal CLI projection.
    directory = journey.home / ".noko" / "nokoapp" / "gmail"
    directory.mkdir(mode=0o700)
    copied = directory / "gmail.db"
    copied.touch(mode=0o600)
    with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as src, \
         closing(sqlite3.connect(copied)) as dst:
        src.backup(dst)
    env = dict(journey.env, HOME=str(journey.home))
    result = subprocess.run(
        [journey.binary, "gmail", "digest", "--account", "reader", "--q", Q, "--first", "2"],
        cwd=journey.home, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=30,
    )
    log = journey.logs / "direct-digest.log"
    log.write_bytes(result.stdout + result.stderr + f"\nexit={result.returncode}\n".encode())
    assert result.returncode == 0 and not result.stderr, log
    # stdout is one JSON line. The stored result is the exact payload
    # without the CLI line terminator.
    assert result.stdout.endswith(b"\n") and result.stdout.count(b"\n") == 1, log
    return result.stdout[:-1]


def result_bytes(journey, run_id):
    folder = journey.run_root / f"h-{run_id:016x}"
    payloads = [path.read_bytes() for path in folder.glob("r-*")]
    return [payload for payload in payloads if payload.startswith(b'{"ok":true,"data":{"threads":')]


def journey(scratch, logs, binary):
    env = {"PATH": "/usr/bin:/bin", "TMPDIR": str(scratch), "TMP": str(scratch),
           "TEMP": str(scratch), "OTEL_SDK_DISABLED": "true"}
    for host in (GMAIL, GOOGLE):
        (scratch / host).mkdir(mode=0o700)
    mail_pki = Pki.generate(scratch / GMAIL, domain=GMAIL)
    oauth_pki = Pki.generate(scratch / GOOGLE, domain=GOOGLE)
    with Server(*mail_pki.leaves["good"], [PROFILE, listed("m1"), detail("m1")]) as mail, \
         Server(*oauth_pki.leaves["good"], []) as oauth:
        collect_cli = sandboxed_cli(scratch / "collect-fixture", binary, mail.port)
        digest_cli = sandboxed_cli(scratch / "offline-fixture", binary)
        j = Journey(logs / "digest", str(collect_cli), endpoints(env, mail, oauth, mail_pki, oauth_pki))
        now = int(time.time())
        j.env["GMAIL_TEST_NOW"] = str(now)
        j.seed("seed-reader", expires=now + 3600)
        collect = j.definition("seed-collection", "collect")
        j.workflow("collect", 1, snapshot=collect)
        j.result(1, 1, 1)
        expected_gets = [(p, ACCESS) for p in (PROFILE_TARGET, GET_FIRST, GET_M1)]
        exact_requests(mail, oauth, expected_gets, 0)
        j.binary = str(digest_cli)

        snapshot = register_digest(j, "saved-digest")
        wrong_first = register_digest(j, "wrong-first", first=3)
        rights = ["--authorize-launch", "--connector-grant", "gmail.digest@reader", "--connector-store-read"]
        j.workflow("missing-store-right", 2, snapshot=snapshot, tail=rights[:-1], exit_code=2)
        j.workflow("duplicate-store-right", 2, snapshot=snapshot, tail=rights + rights[-1:], exit_code=2)
        j.workflow("foreign-effect-right", 2, snapshot=snapshot, tail=rights + ["--allow-send"], exit_code=2)
        j.workflow("wrong-account", 2, snapshot=snapshot, tail=[*rights[:2], "gmail.digest@other", rights[-1]], exit_code=1)
        j.workflow("wrong-checkpoint-key", 3, snapshot=wrong_first, tail=rights, exit_code=1)
        assert not result_bytes(j, 2) and not result_bytes(j, 3)

        database, = j.checkpoints()
        direct = direct_digest(j, database)
        assert json.loads(direct) == {
            "ok": True, "data": {"threads": 1, "messages": 1, "complete": True,
                                 "items": [{"id": "m1", "threadId": "thread",
                                            "snippet": "private snippet"}]},
        }
        terminal = j.workflow("digest", 4, snapshot=snapshot, tail=rights)
        assert terminal["terminal"]["cause"] == "succeeded"
        assert result_bytes(j, 4) == [direct]

        replacement = register_digest(j, "saved-digest", first=3, replace=True)
        assert replacement != snapshot
        j.workflow("terminal-missing-store-right", 4, tail=rights[:-1], exit_code=2)
        j.workflow("terminal-with-no-grant", 4, tail=[], exit_code=1)
        reopened = j.workflow("terminal-same-grant", 4, tail=rights)
        assert reopened["snapshot"] == snapshot
        assert reopened["terminal"]["cause"] == "succeeded"
        assert result_bytes(j, 4) == [direct]
        j.seed("replacement-login", expires=now + 3600)
        j.workflow("terminal-replaced-login", 4, tail=rights, exit_code=1)
        assert result_bytes(j, 4) == [direct]
        exact_requests(mail, oauth, expected_gets, 0)
        (j.logs / "peer-counts.log").write_text(
            f"collection Gmail GETs={len(mail.requests)}; OAuth POSTs={len(oauth.requests)}; digest peer traffic=0\n"
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture_cli", type=Path)
    parser.add_argument("logs", type=Path)
    args = parser.parse_args()
    binary = args.fixture_cli.resolve(strict=True)
    logs = args.logs.resolve()
    logs.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="productivity-host.", dir=logs) as scratch:
        journey(Path(scratch), logs, binary)
    print("Saved Gmail digest matched the direct projection and reopened the original committed bytes.")


if __name__ == "__main__":
    main()
