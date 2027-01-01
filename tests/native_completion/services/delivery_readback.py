"""Compare retained private Check evidence with independently supplied anchors.

Run with: "$PY" -IB tests/native_completion/services/delivery_readback.py LOG ANCHORS

LOG is the complete delivery-export.log. ANCHORS is a private JSON object:
* scope and release from the outer receipt (rehearsal and false);
* revision, source_digest, toolchain_digest, toolchain_path_hex and the four
  dependency_digests from the reviewed inputs and independent measurements;
* command (path_hex, ten identity integers, sha256) from delivery-build, and
  script (same shape) from the independently held offline-command;
* run_correlation (the independently retained correlation digest), parent,
  group, workspace_path_hex and workspace_id (device/inode hex) from run custody;
* icon (length, sha256) from the reviewed synthetic input;
* log_sha256 and sidecar_sha256 (two digests in fixture order), over the
  retained complete log and the original prefixed lines including LF.

All byte strings and digests in the anchors use lowercase hex. Supply anchors
from protected evidence for this run. Values copied from the subject records
cannot establish an independent comparison. Keep lease, isolation, child
containment, teardown and terminal status as separate coordinator evidence.
The correlation anchor binds the full run. The workspace ID supplies the
publication device and excludes the workspace itself from the published nodes.
"""

from hashlib import sha256
from importlib.util import module_from_spec, spec_from_file_location
import json
import os
from pathlib import Path
import re
import shlex
import stat
import struct
import sys


_validator_path = Path(__file__).resolve().parents[3] / "odin/cmd/noko-desktop-image/release_launcher.py"
_spec = spec_from_file_location("private_delivery_readback_validator", _validator_path)
_validator = module_from_spec(_spec)
_spec.loader.exec_module(_validator)

_OBSERVATION = b"Native delivery observation "
_SIDECAR = b"Native stage sidecar "
_SCHEMA = "noko-private-delivery-checked-pair/v1"
_MAX_LINE = 4 * 1024 * 1024
_MAX_LOG = 64 * 1024 * 1024
_MAX_ANCHORS = 16384
_MAX_RECORD = 262144
_MAX_BUILD = 8192
_U64 = 2**64 - 1
_PID_MAX = 2**31 - 1
_PATH_CAP = 1024
_ZERO = bytes(32)
_DEPENDENCIES = ("emaki", "hako-sqlite", "http-tls", "soko")
_VERBS = ("build", "stage", "inspect")
_ROLE_NAMES = ("noko-app", "noko", "noko-storage")
_ROLE_VET = (
    b"-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen",
    b"-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli,storagecli",
    b"-vet-packages:main,storage",
)
_LAYOUT = (
    ("Contents", 1, 0, 0o755),
    ("Contents/Info.plist", 3, 0, 0o644),
    ("Contents/MacOS", 1, 0, 0o755),
    ("Contents/MacOS/noko", 2, 1, 0o755),
    ("Contents/MacOS/noko-app", 2, 0, 0o755),
    ("Contents/MacOS/noko-storage", 2, 2, 0o755),
    ("Contents/Resources", 1, 0, 0o755),
    ("Contents/Resources/NokoAppIcon.icns", 4, 0, 0o644),
)
_MEMBER_LIMIT = {2: 512 * 1024 * 1024, 3: _MAX_RECORD, 4: 16 * 1024 * 1024}
_INPUT_KEYS = (
    "revision source_digest toolchain_digest toolchain_path_hex dependency_digests "
    "run_correlation workspace_path_hex command script"
)
_REFUSAL = "Private delivery readback refused."
_UNAVAILABLE = "Independent private delivery evidence unavailable."


class Refused(ValueError):
    """The retained evidence failed a closed comparison."""


class Unavailable(ValueError):
    """A required external input was not supplied or could not be found."""


def _require(condition):
    if not condition:
        raise Refused(_REFUSAL)


def _keys(value, names):
    _require(type(value) is dict and value.keys() == set(names.split()))


def _array(value, size):
    _require(type(value) is list and len(value) == size)
    return value


def _integer(value, low=0, high=_U64):
    _require(type(value) is int and low <= value <= high)
    return value


def _hex(value, low, high, *, nonzero=False):
    _require(type(value) is str and 2 * low <= len(value) <= 2 * high
             and len(value) % 2 == 0 and re.fullmatch("[0-9a-f]*", value) is not None)
    raw = bytes.fromhex(value)
    _require(not nonzero or any(raw))
    return raw


def _digest(value):
    return _hex(value, 32, 32, nonzero=True)


def _path(raw):
    _require(1 < len(raw) < _PATH_CAP and raw.startswith(b"/") and b"\0" not in raw
             and all(0 < len(part) <= 255 and part not in (b".", b"..")
                     for part in raw[1:].split(b"/")))
    return raw


def _path_hex(value):
    return _path(_hex(value, 2, _PATH_CAP - 1))


def _node_id(value):
    raw = _hex(value, 16, 16)
    _require(any(raw[8:]))
    return raw


def _blob(value, low, high):
    _keys(value, "length sha256 hex")
    length = _integer(value["length"], low, high)
    raw = _hex(value["hex"], length, length)
    _require(sha256(raw).digest() == _digest(value["sha256"]))
    return raw


def _unique(pairs):
    values = {}
    for key, value in pairs:
        _require(key not in values)
        values[key] = value
    return values


def _json_int(text):
    _require(len(text) <= 21 and text != "-0")
    return _integer(int(text), -(2**63))


def _reject_number(_):
    raise Refused(_REFUSAL)


def _document(raw):
    try:
        return json.loads(raw.decode("ascii"), object_pairs_hook=_unique, parse_int=_json_int,
                          parse_float=_reject_number, parse_constant=_reject_number)
    except (ValueError, RecursionError):
        raise Refused(_REFUSAL) from None


def _line_document(line, prefix):
    raw = line[len(prefix):-1]
    _require(raw.startswith(b"{") and raw.endswith(b"}")
             and re.fullmatch(rb"[ -~]+", raw) is not None)
    return _document(raw)


def _same(actual, expected):
    """Compare decoded structures without Python's bool/int equivalence."""
    if type(actual) is not type(expected):
        return False
    if type(expected) is dict:
        return actual.keys() == expected.keys() and all(_same(actual[k], v) for k, v in expected.items())
    if type(expected) is list:
        return len(actual) == len(expected) and all(_same(a, b) for a, b in zip(actual, expected))
    return actual == expected


def _executable(value):
    _keys(value, "path_hex identity sha256")
    path = _path_hex(value["path_hex"])
    identity = _array(value["identity"], 10)
    for field in identity:
        _integer(field, -(2**63))
    mode = _integer(identity[2], 0, 0xffff)
    _require(stat.S_ISREG(mode) and mode & stat.S_IXUSR and not mode & 0o7022
             and identity[5] == 1 and identity[6] > 0)
    return path, identity[6], _digest(value["sha256"])


def _anchors(value):
    _keys(value, _INPUT_KEYS + " scope release parent group workspace_id icon log_sha256 sidecar_sha256")
    _require(value["scope"] == "rehearsal" and value["release"] is False)
    _hex(value["revision"], 20, 20, nonzero=True)
    for field in ("source_digest", "toolchain_digest", "run_correlation", "log_sha256"):
        _digest(value[field])
    _path_hex(value["toolchain_path_hex"])
    _path_hex(value["workspace_path_hex"])
    _node_id(value["workspace_id"])
    dependencies = value["dependency_digests"]
    _keys(dependencies, " ".join(_DEPENDENCIES))
    for digest in dependencies.values():
        _digest(digest)
    _integer(value["parent"], 2, _PID_MAX)
    _integer(value["group"], 2, _PID_MAX)
    _keys(value["icon"], "length sha256")
    _integer(value["icon"]["length"], 1, _MEMBER_LIMIT[4])
    _digest(value["icon"]["sha256"])
    for pin in _array(value["sidecar_sha256"], 2):
        _digest(pin)

    command, _, _ = _executable(value["command"])
    script, size, digest = _executable(value["script"])
    _require(command.endswith(b"/command") and script.endswith(b"/offline-command"))
    command_id, script_id = value["command"]["identity"], value["script"]["identity"]
    _require(command_id[:2] != script_id[:2] and command_id[3] == script_id[3]
             and script_id[2] == stat.S_IFREG | 0o700)
    # Verify the reviewed exec chain from the anchored command and script
    # identity. No path from the evidence is opened or executed.
    argv = ["/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)",
            os.fsdecode(command)]
    wrapper = os.fsencode('#!/bin/sh\nexec ' + shlex.join(argv) + ' "$@"\n')
    _require(len(wrapper) == size and sha256(wrapper).digest() == digest)
    return value


def _text(raw):
    return struct.pack(">I", len(raw)) + raw


def _member(name, kind, role, mode, length, digest):
    return _text(name.encode("ascii")) + struct.pack(">IIIQ32s", kind, role, mode, length, digest)


def _members(rows, icon):
    section = [struct.pack(">I", len(_LAYOUT))]
    roles = {}
    for row, (name, kind, role, mode) in zip(_array(rows, len(_LAYOUT)), _LAYOUT):
        _keys(row, "name kind role mode length sha256")
        _require(row["name"] == name and all(
            _integer(row[key]) == expected for key, expected in
            (("kind", kind), ("role", role), ("mode", mode))
        ))
        if kind == 1:
            length = _integer(row["length"], 0, 0)
            digest = _hex(row["sha256"], 32, 32)
            _require(digest == _ZERO)
        else:
            length = _integer(row["length"], 1, _MEMBER_LIMIT[kind])
            digest = _digest(row["sha256"])
        if kind == 2:
            roles[role] = {"name": _ROLE_NAMES[role], "length": length, "sha256": digest.hex()}
        if kind == 4:
            _require(_same({"length": length, "sha256": digest.hex()}, icon))
        section.append(_member(name, kind, role, mode, length, digest))
    return b"".join(section), roles


def _publication(value, label, limit, nodes, generations):
    _keys(value, "leaf directory_id record_id record")
    leaf = value["leaf"]
    prefix = label + "-"
    _require(type(leaf) is str and leaf.startswith(prefix))
    generation = _hex(leaf[len(prefix):], 16, 16, nonzero=True)
    _require(generation not in generations)
    generations.add(generation)
    for key in ("directory_id", "record_id"):
        node = _node_id(value[key])
        _require(node[:8] == nodes[0][:8] and node not in nodes)
        nodes.append(node)
    record = _blob(value["record"], 1, limit)
    return generation, record


def _compiler_words(anchors, generation, version, role):
    executable = _path(_path_hex(anchors["toolchain_path_hex"]) + b"/odin")
    leaf = _ROLE_NAMES[role].encode("ascii")
    output = _path(_path_hex(anchors["workspace_path_hex"])
                   + b"/.build-" + generation.hex().encode("ascii") + b"/" + leaf)
    args = (
        executable, b"build", b"odin/cmd/" + leaf, b"-target:darwin_arm64",
        b"-minimum-os-version:14.0", b"-thread-count:1", b"-no-rpath",
        b"-extra-linker-flags:-Wl,-no_source_version", b"-vet", b"-vet-nil-deref",
        b"-vet-uninitialized", b"-vet-atomic-access", _ROLE_VET[role], b"-o:none",
        b"-out:" + output,
    )
    if role == 1:
        args += (b"-define:NOKO_VERSION=" + version,)
    return struct.pack(">I", len(args)) + b"".join(map(_text, args))


def _expected_build_record(anchors, generation, version, fixture, roles):
    # Compare the entire record to bytes derived from the fixed native layout,
    # trusted setup and separately measured stage rows. Every length, argument,
    # build-copy member and end offset must agree.
    record = [
        _text(b"noko-desktop-build/v1"), generation, fixture,
        _text(anchors["revision"].encode("ascii")), _digest(anchors["source_digest"]),
        _digest(anchors["toolchain_digest"]), struct.pack(">I", 1), _text(b"darwin_arm64"),
        struct.pack(">I", len(_DEPENDENCIES)),
    ]
    for name in _DEPENDENCIES:
        record += [_text(name.encode("ascii")), _digest(anchors["dependency_digests"][name])]
    for role, name in enumerate(_ROLE_NAMES):
        facts = roles[role]
        record += [_compiler_words(anchors, generation, version, role),
                   _member(name, 2, role, 0o755, facts["length"], _digest(facts["sha256"]))]
    return b"".join(record)


def _wait(row, anchors, tail, authorize, prior, children) -> _validator.DeliveryResult:
    _keys(row, "spawn_argv_hex command_argv_hex argv_sha256 parent pid group birth_us image_hex "
          "waited_pid wait_status issued_before issued_after consumed_before consumed_after "
          "challenge_accepted channel_eof result")
    tail_hex = [word.hex() for word in tail]
    image = anchors["command"]["path_hex"]
    wrapper = anchors["script"]["path_hex"]
    _require(_same(row["spawn_argv_hex"], [wrapper, *tail_hex])
             and _same(row["command_argv_hex"], [image, *tail_hex])
             and row["image_hex"] == image
             and _digest(row["argv_sha256"]) == sha256(b"\0".join(tail) + b"\0").digest())
    parent = _integer(row["parent"], 2, _PID_MAX)
    group = _integer(row["group"], 2, _PID_MAX)
    pid = _integer(row["pid"], 2, _PID_MAX)
    birth = _integer(row["birth_us"], 1)
    child = (pid, birth)
    _require(parent == anchors["parent"] and group == anchors["group"] and pid != parent
             and child not in children and _integer(row["waited_pid"], 2, _PID_MAX) == pid)
    children.add(child)

    # A successful Darwin waitpid word for exit zero is exactly zero.
    status = _integer(row["wait_status"], 0, 0)
    _require(os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0
             and row["challenge_accepted"] is authorize and row["channel_eof"] is True)
    issued, issued_after, consumed, consumed_after = (
        _integer(row[key]) for key in ("issued_before", "issued_after", "consumed_before", "consumed_after")
    )
    _require(prior[0] <= issued and prior[1] <= consumed <= issued)
    if authorize:
        _require(issued_after == issued + 1 and consumed_after == issued_after)
    else:
        _require(issued_after == issued and consumed_after == consumed)
    prior[:] = issued_after, consumed_after

    result = row["result"]
    _keys(result, "exit stdout stderr")
    code = _integer(result["exit"], 0, 0)
    _require(code == os.waitstatus_to_exitcode(status))
    return code, _blob(result["stdout"], 2, _MAX_RECORD), _blob(result["stderr"], 0, 0)


def _observation(row, sidecar, number, anchors, nodes, generations, prior, children):
    _keys(row, _INPUT_KEYS + " schema close fixture_index expected waited build stage members")
    _require(row["schema"] == _SCHEMA and row["close"] == "closed"
             and _integer(row["fixture_index"], number, number) == number
             and all(_same(row[key], anchors[key]) for key in _INPUT_KEYS.split()))
    version = ("1.0.0", "1.1.0")[number - 1]
    v = version.encode("ascii")
    fixture = _text(v) + struct.pack(">Q", number)
    build_id, build = _publication(row["build"], "build", _MAX_BUILD, nodes, generations)
    stage_id, stage = _publication(row["stage"], "stage", _MAX_RECORD, nodes, generations)
    inventory, roles = _members(row["members"], anchors["icon"])
    _require(build == _expected_build_record(anchors, build_id, v, fixture, roles))
    build_hash = sha256(build).digest()
    tree = sha256(_text(b"noko-desktop-tree/v1") + inventory).digest()
    _require(stage == (_text(b"noko-desktop-bundle/v1") + stage_id + build_hash
                       + fixture + inventory + tree))
    build_pin = build_id.hex() + ":" + build_hash.hex()
    bundle_pin = stage_id.hex() + ":" + sha256(stage).hexdigest()
    expected = _validator.DeliveryExpected(version, 1, number, build_pin, bundle_pin, tree.hex())
    _require(_same(row["expected"], {
        "version": version, "minimum_build_number": 1, "build_number": number,
        "build_pin": build_pin, "bundle_pin": bundle_pin, "tree_digest": tree.hex(),
    }))
    _require(_same(sidecar, {
        "bundle_pin": bundle_pin, "version": version, "build_number": number,
        "tree_digest": tree.hex(), "roles": {str(role): facts for role, facts in roles.items()},
        "record_length": len(stage), "record_hex": stage.hex(), "result": "matched",
    }))

    tails = (
        (b"build", b"--version", v, b"--build-number", str(number).encode("ascii")),
        (b"stage", b"--build", build_pin.encode("ascii")),
        (b"inspect", b"--bundle", bundle_pin.encode("ascii")),
    )
    waited = row["waited"]
    _keys(waited, "build stage inspect")
    results = {
        verb: _wait(waited[verb], anchors, tail, verb != "inspect", prior, children)
        for verb, tail in zip(_VERBS, tails)
    }
    # Pass the unchanged formatter bytes to the exact reviewed comparison.
    _require(_validator.delivery_outputs_match(expected, **results))


def _scan(stream, anchors, size):
    records = []
    prefixes = (_SIDECAR, _SIDECAR, _OBSERVATION, _OBSERVATION)
    digest = sha256()
    total = 0
    while line := stream.readline(_MAX_LINE + 1):
        total += len(line)
        _require(total <= size and len(line) <= _MAX_LINE and line.endswith(b"\n"))
        digest.update(line)
        for prefix in (_SIDECAR, _OBSERVATION):
            if prefix in line:
                slot = len(records)
                _require(slot < len(prefixes) and prefix == prefixes[slot] and line.startswith(prefix))
                records.append(line)
                break
    _require(total == size and digest.digest() == _digest(anchors["log_sha256"])
             and len(records) == len(prefixes))
    for line, expected in zip(records[:2], anchors["sidecar_sha256"]):
        _require(sha256(line).digest() == _digest(expected))

    nodes = [_node_id(anchors["workspace_id"])]
    generations, children, prior = set(), set(), [0, 0]
    for index in range(2):
        _observation(_line_document(records[2 + index], _OBSERVATION),
                     _line_document(records[index], _SIDECAR), index + 1,
                     anchors, nodes, generations, prior, children)


def _read_private(path, limit, consume):
    flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        raise Unavailable(_UNAVAILABLE) from None
    try:
        before = os.fstat(fd)
        _require(stat.S_ISREG(before.st_mode) and before.st_uid == os.geteuid()
                 and not before.st_mode & 0o077 and before.st_nlink == 1
                 and 0 < before.st_size <= limit)
        with open(fd, "rb", closefd=False) as stream:
            value = consume(stream, before.st_size)
        after = os.fstat(fd)
        named = os.stat(path, follow_symlinks=False)
        _require(all(os.path.samestat(before, info) and
                     (info.st_mode, info.st_uid, info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
                     == (before.st_mode, before.st_uid, before.st_nlink, before.st_size,
                         before.st_mtime_ns, before.st_ctime_ns)
                     for info in (after, named)))
        return value
    finally:
        os.close(fd)


def _read_anchors(stream, size):
    raw = stream.read(size + 1)
    _require(len(raw) == size)
    return _anchors(_document(raw))


def readback(log_path, anchor_path):
    """Return normally only when both retained records match their anchors."""
    if log_path is None or anchor_path is None:
        raise Unavailable(_UNAVAILABLE)
    try:
        anchors = _read_private(anchor_path, _MAX_ANCHORS, _read_anchors)
        _read_private(log_path, _MAX_LOG, lambda stream, size: _scan(stream, anchors, size))
    except Unavailable:
        raise
    except (OSError, ValueError, TypeError, RecursionError):
        raise Refused(_REFUSAL) from None


def main(argv):
    if len(argv) != 2:
        print(_UNAVAILABLE, file=sys.stderr)
        return 2
    try:
        readback(*argv)
    except Unavailable:
        print(_UNAVAILABLE, file=sys.stderr)
        return 2
    except Refused:
        print(_REFUSAL, file=sys.stderr)
        return 1
    print("Both private delivery observations match the supplied anchors and reviewed formatter fields.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
