"""Bounded private framing for two already checked delivery observations."""

from hashlib import sha256
import json

from launcher_darwin import PATH_CAP
from launcher_receipt import MAX_RECORD
from launcher_session import LAYOUT, MEMBER_LIMITS

PREFIX = b"Native delivery observation "
SCHEMA = "noko-private-delivery-checked-pair/v1"
MAX_LINE = 4 * 1024 * 1024


def correlation(caller, run, run_root, workspace, install, source, toolchain):
    """Hash the seven 16-byte fields in this order, without emitting caller or run."""
    fields = (caller, run, run_root, workspace, install, source, toolchain)
    assert all(type(field) is bytes and len(field) == 16 and any(field) for field in fields)
    return sha256(b"".join(fields)).hexdigest()


def _blob(raw, low, high):
    assert type(raw) is bytes and low <= len(raw) <= high
    return {"length": len(raw), "sha256": sha256(raw).hexdigest(), "hex": raw.hex()}


def _path(raw):
    assert type(raw) is bytes and 1 < len(raw) < PATH_CAP and raw.startswith(b"/") and b"\0" not in raw
    return raw.hex()


def _executable(facts):
    path, identity, digest = facts
    # Same stat tuple and ordering as the coordinator's delivery-build entry.
    assert type(identity) is tuple and len(identity) == 10
    assert all(type(field) is int and -(2**63) <= field < 2**64 for field in identity)
    assert type(digest) is bytes and len(digest) == 32 and any(digest)
    return {"path_hex": _path(path), "identity": identity, "sha256": digest.hex()}


def _wait(row, arg_count):
    code, stdout, stderr = row.result
    assert type(code) is int and code == 0
    wrapper, *tail = row.argv
    assert len(tail) == arg_count
    assert all(type(word) is bytes and 0 < len(word) <= 512 and b"\0" not in word for word in tail)
    assert type(row.argv_sha256) is bytes and len(row.argv_sha256) == 32
    image = _path(row.image)
    tail_hex = [word.hex() for word in tail]
    return {
        "spawn_argv_hex": [_path(wrapper), *tail_hex],
        "command_argv_hex": [image, *tail_hex],
        "argv_sha256": row.argv_sha256.hex(),
        "parent": row.parent, "pid": row.pid, "group": row.group, "birth_us": row.birth_us,
        "image_hex": image,
        "waited_pid": row.waited_pid, "wait_status": row.wait_status,
        "issued_before": row.issued_before, "issued_after": row.issued_after,
        "consumed_before": row.consumed_before, "consumed_after": row.consumed_after,
        "challenge_accepted": row.challenge_accepted, "channel_eof": row.channel_eof,
        "result": {"exit": code, "stdout": _blob(stdout, 2, MAX_RECORD), "stderr": _blob(stderr, 0, 0)},
    }


def _publication(publication, label, limit):
    assert type(publication.leaf) is bytes and len(publication.leaf) == len(label) + 33
    assert publication.leaf.startswith(label + b"-")
    assert all(type(node) is bytes and len(node) == 16
               for node in (publication.directory_id, publication.record_id))
    return {
        "leaf": publication.leaf.decode("ascii"),
        "directory_id": publication.directory_id.hex(),
        "record_id": publication.record_id.hex(),
        "record": _blob(publication.record, 1, limit),
    }


def _member(member, layout):
    name, kind, role, mode = layout
    assert (member.name, member.kind, member.role, member.mode) == layout
    assert type(member.length) is int and 0 <= member.length <= MEMBER_LIMITS.get(kind, 0)
    assert type(member.digest) is bytes and len(member.digest) == 32
    return {"name": name.decode("ascii"), "kind": kind, "role": role, "mode": mode,
            "length": member.length, "sha256": member.digest.hex()}


def _line(index, common, pair):
    build, stage, rows = pair
    expected = stage.expected
    version, number = (("1.0.0", 1), ("1.1.0", 2))[index - 1]
    assert (expected.version, expected.build_number, expected.minimum_build_number) == (version, number, 1)
    assert len(expected.build_pin) == len(expected.bundle_pin) == 97 and len(expected.tree_digest) == 64
    assert len(stage.members) == len(LAYOUT) and len(rows) == 3
    body = {
        **common,
        "fixture_index": index,
        "expected": {
            "version": expected.version,
            "minimum_build_number": expected.minimum_build_number,
            "build_number": expected.build_number,
            "build_pin": expected.build_pin,
            "bundle_pin": expected.bundle_pin,
            "tree_digest": expected.tree_digest,
        },
        "workspace_path_hex": _path(stage.workspace.path),
        "waited": {verb: _wait(row, arg_count) for verb, arg_count, row in
                   zip(("build", "stage", "inspect"), (5, 3, 3), rows)},
        "build": _publication(build.publication, b"build", 8192),
        "stage": _publication(stage.publication, b"stage", MAX_RECORD),
        "members": [_member(member, layout) for member, layout in zip(stage.members, LAYOUT)],
    }
    line = PREFIX + json.dumps(body, ensure_ascii=True, sort_keys=True, separators=(",", ":"),
                               allow_nan=False).encode("ascii") + b"\n"
    assert len(line) <= MAX_LINE and line.count(b"\n") == 1
    return line


def emit(stream, pairs, *, inputs, run_correlation, command, script):
    """Release both rows after closure. A short write or failed flush refuses the run."""
    assert type(pairs) is tuple and len(pairs) == 2
    assert len(inputs.revision) == 40 and len(run_correlation) == 64
    pins = (inputs.source_digest, inputs.toolchain_digest, *inputs.dependency_digests)
    assert len(pins) == 6 and all(type(pin) is bytes and len(pin) == 32 and any(pin) for pin in pins)
    common = {
        "schema": SCHEMA,
        "revision": inputs.revision,
        "source_digest": inputs.source_digest.hex(),
        "toolchain_digest": inputs.toolchain_digest.hex(),
        "toolchain_path_hex": _path(inputs.toolchain_path),
        "dependency_digests": dict(zip(("emaki", "hako-sqlite", "http-tls", "soko"),
                                       (pin.hex() for pin in inputs.dependency_digests))),
        "run_correlation": run_correlation,
        "command": _executable(command),
        "script": _executable(script),
        "close": "closed",
    }
    lines = tuple(_line(index, common, pair) for index, pair in enumerate(pairs, 1))
    for line in lines:
        if stream.write(line) != len(line):
            raise ValueError("short delivery observation write")
        stream.flush()
