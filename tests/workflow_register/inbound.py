#!/usr/bin/env python3
"""Exercise the shipped worker registration and catalog commands offline.

Usage: python3 -B tests/workflow_register/inbound.py NOKO [NOKO ...]
"""
from contextlib import ExitStack
from hashlib import sha256
import json
import os
from pathlib import Path
import struct
import sys

from check import Fixture, KEY, require

PINNED = (
    b'{"id":"chat-test","nodes":[{"id":"reply","kind":"plugin",'
    b'"pluginId":"noko/chat-reply-worker","version":"1","config":{"textTemplate":"Synthetic reply"}}],'
    b'"steps":[{"id":"reply","nodeId":"reply"}]}'
)

COMPOSED = (
    b'{"id":"chat-test","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker",'
    b'"config":{"textTemplate":"{{input.replyText}}"}},{"id":"prepare","kind":"plugin",'
    b'"pluginId":"noko/json-compose","version":"1","config":{"payload":{"replyText":"{{message}}"}}}],'
    b'"steps":[{"id":"start","nodeId":"prepare"},{"id":"end","nodeId":"reply"}],'
    b'"transitions":[{"fromStepId":"start","toStepId":"end"}]}\n'
)


def pair(source):
    revision = sha256(source).digest()
    return revision, sha256(b"noko/inbound-chat-reply/v1\0" + revision).digest()


def verify_snapshot(fixture, identifier, source, sequence, graph):
    revision, instance = pair(source)
    detail = fixture.show(identifier)
    authority, stored_id, stored_sequence = detail["snapshot"].split("/")
    require(stored_id == identifier and stored_sequence == str(sequence), "snapshot identity")
    require(detail["originId"] == f"{authority}/{identifier}", "catalog origin")
    require(detail["revision"] == revision.hex() and detail["instance"] == instance.hex(), "detail digests")
    require(detail["graph"] == graph, f"numeric projection: {detail['graph']}")
    require(fixture.export(identifier) == source, "exact export")
    shown = json.loads(fixture.call("show", identifier, "--output", "json"))
    require(shown["digest"] == revision.hex() and shown["definition"] == json.loads(source), "verified registry source")
    _, tables = fixture.state()
    stored = [row for row in tables["history"] if row[:2] == (identifier, sequence)]
    require(len(stored) == 1 and stored[0][-3:] == (b"\x01", revision + instance, len(source)), "stored digest pair")
    return detail


def verify_register_receipt(fixture, detail, source, sequence, overwrite):
    authority, identifier, _ = detail["snapshot"].split("/")
    name = identifier.encode()
    frame = (
        b"noko-register-request-1" + bytes.fromhex(authority)
        + struct.pack(">Q", len(name)) + name + struct.pack(">Q", sequence)
        + sha256(source).digest() + struct.pack(">Q", int(overwrite))
    )
    key = sha256(frame).digest()[:16].hex()
    receipt = json.loads(fixture.call("catalog", "receipt", key))
    require(receipt == {"commit": detail["commit"], "snapshots": [detail["snapshot"]]}, "receipt from authored bytes")


def assert_unchanged(fixture, args, reason, **kwargs):
    before = fixture.state()
    call = fixture.process(["workflow", *args], **kwargs)
    require(call.returncode == 1 and call.stdout == b"" and reason in call.stderr, f"refusal {args}: {call}")
    require(fixture.state() == before, f"refused command changed the catalog: {args}")


def stdin_and_restore(fixture):
    help_text = fixture.call("register", "--help", env=fixture.plain)
    require(b"noko/chat-reply-worker" in help_text and b"reply grant" in help_text, "registration help")
    fixture.call("catalog", "init")
    simple = {"entry": 0, "max_issues": 1, "node_steps": [1], "step_node": [0], "edges": []}
    composed = {"entry": 0, "max_issues": 2, "node_steps": [1, 1], "step_node": [1, 0], "edges": [[0, 1]]}
    registered = json.loads(fixture.call("register", "-", "--output", "json", stdin=PINNED))
    first = verify_snapshot(fixture, "chat-test", PINNED, 1, simple)
    require(registered == {"digest": first["revision"], "id": "chat-test", "revision": 1, "workflow_id": "chat-test"}, "register output")
    verify_register_receipt(fixture, first, PINNED, 0, False)
    require(fixture.call("catalog", "inspect", "chat-test") == b"nodes=1 steps=1 edges=0 entry=0\n", "inspect")
    assert_unchanged(fixture, ["catalog", "run", "chat-test", "--expected", first["snapshot"]], b"Unsupported")
    assert_unchanged(fixture, ["catalog", "inspect", "chat-test", "--param", "extra=value"], b"Invalid_Input")
    assert_unchanged(fixture, ["catalog", "inspect", "chat-test", "--allow-dependency", "other"], b"Invalid_Input")

    for invalid, reason in (
        (PINNED.replace(b'"id":"chat-test"', b'"f\\u006frmat":"noko-local-v1","id":"chat-test"'), b"Invalid_Input"),
        (PINNED.replace(b'"version":"1"', b'"version":"2"'), b"Invalid_Input"),
        (PINNED.replace(b'Synthetic reply', b'{{input..text}}'), b"Invalid_Input"),
        (PINNED + b'{}', b"noko:"),
        (PINNED + b' ' * (1024 * 1024), b"noko:"),
    ):
        assert_unchanged(fixture, ["register", "-", "--overwrite"], reason, stdin=invalid)

    fixture.call("register", fixture.source("worker.json", COMPOSED), "--overwrite")
    second = verify_snapshot(fixture, "chat-test", COMPOSED, 2, composed)
    verify_register_receipt(fixture, second, COMPOSED, 1, True)
    command = ["catalog", "restore", "chat-test", first["snapshot"], "--request", KEY.format(99), "--reason", "offline fixture"]
    assert_unchanged(fixture, [*command, "--expected", first["snapshot"]], b"Conflict")
    restored = json.loads(fixture.call(*command, "--expected", second["snapshot"]))
    third = verify_snapshot(fixture, "chat-test", PINNED, 3, simple)
    require(third["restore"] == "1" and third["parent"] == "2", "restore provenance")
    require(restored["snapshots"] == [third["snapshot"]] and len({first["snapshot"], second["snapshot"], third["snapshot"]}) == 3, "fresh restore sequence")
    assert_unchanged(fixture, ["catalog", "run", "chat-test", "--expected", third["snapshot"]], b"Unsupported")


def relative_file(fixture, rename=False):
    fixture.call("catalog", "init")
    name = "renamed" if rename else "chat-test"
    args = ["--id", name] if rename else []
    out = json.loads(fixture.call("register", fixture.source("worker.json", COMPOSED), *args, "--output", "json"))
    expected = COMPOSED.replace(b'"id":"chat-test"', b'"id":"renamed"', 1) if rename else COMPOSED
    graph = {"entry": 0, "max_issues": 2, "node_steps": [1, 1], "step_node": [1, 0], "edges": [[0, 1]]}
    detail = verify_snapshot(fixture, name, expected, 1, graph)
    verify_register_receipt(fixture, detail, expected, 0, False)
    require(out["digest"] == sha256(expected).hexdigest(), "the digest covers the exact post-rename source")
    bundle = fixture.job / "project" / "bundle"
    bundle.mkdir(mode=0o700)
    (bundle / "workflow.json").write_bytes(expected)
    (bundle / "workflow.json").chmod(0o600)
    assert_unchanged(fixture, ["register", "bundle", "--id", "bundle-test"], b"Invalid_Input")


def main():
    require(len(sys.argv) > 1 and os.environ.get("TMPDIR"), "usage: inbound.py NOKO [NOKO ...]")
    for binary in sys.argv[1:]:
        for exercise in (stdin_and_restore, relative_file, lambda f: relative_file(f, True)):
            with ExitStack() as stack:
                fixture = Fixture(str(Path(binary).resolve()), stack)
                exercise(fixture)
        print(f"inbound definition CLI passed: {binary}", flush=True)


if __name__ == "__main__":
    main()
