"""Launcher and evidence for synthetic direct Private_Copy Case 1."""

from collections import Counter
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
import errno
import fcntl
import os
import re
from pathlib import Path
import secrets
import select
import signal
import socket
import stat
import struct
import sys
import time
from types import MappingProxyType

import private_copy_oracle as oracle
import test_offline_source_readers as seed

check = oracle.check
files = oracle.files
need = oracle.need
ReaderError = oracle.ReaderError
digest = seed.digest
blob = seed.text
LOG_CAP = 16 << 20
EXCHANGE_NS = 5_000_000_000
TIMEOUT_NS = 120_000_000_000
DELAY_SECONDS = 0.1
SENTINELS = ((b"sentinel", b"keep"),)
FILE_SLOTS = (1, 3, 4, 5, 7)
STEPS = {"Produce_Grant": 1, "Build_Argv": 2, "Source_Recheck": 7, "Private_Copy": 8}
COMPLETE = b"\x01\0\0"
ERRORS = ("None", "Invalid", "Bounds", "Allocation", "Version", "Metadata", "Icon", "Image",
          "Record", "Pin", "Membership", "Identity", "Stale", "Busy", "Authority",
          "Recovery_Required", "Unsupported", "IO", "Cancelled", "Timeout")
WORKER_CALLS = (
    "", "Baseline_Decode", "Workspace_Open", "Store_Open", "Bind", "Build_Inventory",
    "Release_Inventory", "Baseline_Equal", "Encode_Original", "Encode_Observed",
    "Inventory_Bytes", "Inventory_Ack", "Inspect_Staged", "Workspace_Close", "Store_Close",
    "Inspect_Ack", "Open_Decode", "Parse", "Decide", "Project", "Expected", "Bind_Projection",
    "Walk_Open", "Consume", "Read", "Baseline_Matches", "Continuity", "Copy", "Walk",
    "Contain", "Walk_Close", "Descriptor_Close", "Current", "Containment", "Direct_Current",
    "Source_Observe", "Disk_Observe", "Files_Stable", "Walk_Observe",
)
STEP_NAMES = {0: None, **{value: name for name, value in STEPS.items()}}
DECISION_CALLS = (5, 6, 12)
DECISIONS = ("Allow", "Malformed", "Mismatch", "Stale", "Busy", "Unauthorized", "Recovery_Required")
REPORT_RETURNS = ((22, 1), (24, 1), (24, 2), (27, 1), (28, 1), (29, 1), (30, 1))
# Report bits attest separately to distinct immutable reads, continuity,
# disjoint walk buffers, empty later evidence, and worker descriptor census.
REPORT_FLAGS = 0x1f


@dataclass(frozen=True)
class Case:
    id: int


CASE_ONE = Case(1)
CaseEvidence = dict


def clock_ns():
    # Same time domain as OfflineRun.clock_ns, without loading the launcher.
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)


def _fresh(used):
    while True:
        value = secrets.token_bytes(16)
        if any(value) and value not in used:
            used.add(value)
            return value


def _id(pair):
    device, inode = pair
    need(0 < device < 2**32 and 0 < inode < 2**64, "Darwin wire identity")
    return struct.pack(">QQ", device, inode)


def _root(path):
    return check.Root(str(path), files.identity(path.lstat()))


def _root_wire(root):
    return _id(root.id) + blob(oracle.canonical_path(root.path))


def _pin(pin):
    check.require_pin(pin)
    return pin.generation + pin.digest


def _stamp(stamp):
    tag, hashed = stamp
    need(len(hashed) == 32 and (tag == 1 and hashed == files.ZERO
                               or tag == 2 and hashed != files.ZERO), "wire stamp")
    return bytes([tag]) + hashed


def _time(parts):
    sec, ns = parts
    need(-(2**63) <= sec < 2**63 and 0 <= ns < 10**9, "wire timestamp")
    return struct.pack(">qq", sec, ns)


def _node_wire(stats, stamp):
    identity, mode, uid, gid, links, size, mtime, ctime, birth, flags, generation = stats
    need(stat.S_IFMT(mode) in (stat.S_IFDIR, stat.S_IFREG) and mode < 2**16
         and not mode & 0o7022 and flags == 0 and 0 <= size < 2**63
         and 0 < links < 2**64 and (stat.S_ISDIR(mode) or links == 1)
         and all(0 <= value < 2**32 for value in (uid, gid, generation)), "wire node stat")
    return (_id(identity) + struct.pack(">HIIqQ", mode, uid, gid, size, links)
            + _time(divmod(mtime, 10**9)) + _time(divmod(ctime, 10**9)) + _time(birth)
            + struct.pack(">II", flags, generation) + _stamp(stamp))


def _inventory(baseline, creation):
    roots = tuple(anchor.root for anchor in baseline.roots)
    need(len(roots) == 4 and len(baseline.nodes) == 17 and len(creation) == 9,
         "inventory shape")
    need(len(set(baseline.identities)) == 21, "inventory identity aliases")
    root_wire = []
    for root in roots:
        raw = oracle.canonical_path(root.path)
        root_wire.append(_id(root.id) + raw.ljust(1024, b"\0"))
    evidence = baseline.nodes[4]
    seal, = (data for node, _, data in baseline.sealed_files if node is evidence)
    pins = _pin(baseline.build_pin) + _pin(baseline.bundle_pin)
    measured = tuple(_id(node.id) + _stamp(node.stamp) for node in baseline.nodes[8:])
    need(tuple(creation) == measured and len(seal) == 558 and seal[85:526] == b"".join(measured),
         "initial creation witnesses")
    raw = (b"".join(root_wire) + pins + seal + b"".join(creation)
           + b"".join(_node_wire(node.stats, node.stamp) for node in baseline.nodes))
    need(len(raw) == 7482, "inventory wire width")
    return raw


class OwnedTree:
    """Only remove the exact creations, by held parents and checked identity."""

    def __init__(self, parent_fd):
        self.parent_fd = parent_fd
        self.entries = []
        self.parents = {}
        self.fenced = set()
        self.fenced_branch = None

    def mkdir(self, parent, leaf, mode=0o700):
        os.mkdir(leaf, 0o700, dir_fd=parent)
        named = files.lookup(parent, leaf)
        self.entries.append((parent, leaf, files.identity(named), True, None))
        fd = os.open(leaf, oracle.OPEN_DIR, dir_fd=parent)
        self.entries[-1] = (*self.entries[-1][:4], fd)
        need(files.identity(os.fstat(fd)) == files.identity(named), "created directory identity")
        self.parents[fd] = (parent, leaf, files.identity(named))
        os.fchmod(fd, mode)
        return fd

    def file(self, parent, leaf):
        fd = os.open(leaf, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                     0o600, dir_fd=parent)
        try:
            self.entries.append((parent, leaf, files.identity(os.fstat(fd)), False, None))
        except BaseException:
            os.close(fd)
            raise
        return fd

    def write(self, parent, leaf, data, mode):
        fd = self.file(parent, leaf)
        try:
            _write_all(fd, data)
            os.fchmod(fd, mode)
        finally:
            os.close(fd)

    def fence(self, fd):
        self.fenced_branch = fd
        while fd != self.parent_fd:
            self.fenced.add(fd)
            fd = self.parents[fd][0]

    def cleanup(self):
        failures = []
        for parent, leaf, identity, directory, fd in reversed(self.entries):
            try:
                if fd in self.fenced or parent == self.fenced_branch:
                    continue
                ancestor = parent
                while ancestor != self.parent_fd:
                    owner, name, expected = self.parents[ancestor]
                    info = files.lookup(owner, name)
                    need(stat.S_ISDIR(info.st_mode) and files.identity(info) == expected,
                         "fixture cleanup ancestor identity")
                    ancestor = owner
                named = files.lookup(parent, leaf)
                need(files.identity(named) == identity and
                     (stat.S_ISDIR(named.st_mode) if directory else
                      stat.S_ISREG(named.st_mode) and named.st_nlink == 1),
                     "fixture cleanup identity")
                if directory:
                    os.rmdir(leaf, dir_fd=parent)
                else:
                    os.unlink(leaf, dir_fd=parent)
            except (OSError, ReaderError):
                failures.append(os.fsdecode(leaf))
            finally:
                if fd is not None:
                    try:
                        os.close(fd)
                    except OSError:
                        failures.append(os.fsdecode(leaf))
        self.entries.clear()
        self.parents.clear()
        need(not failures, "fixture cleanup fenced: " + ", ".join(failures))


def _write_all(fd, data):
    pending = memoryview(data)
    while pending:
        count = os.write(fd, pending)
        need(count > 0, "file write progress")
        pending = pending[count:]


@contextmanager
def _work_lock(fd):
    reopened = os.open(b".", oracle.OPEN_DIR, dir_fd=fd)
    try:
        need(files.identity(os.fstat(reopened)) == files.identity(os.fstat(fd)), "workspace lock identity")
        fcntl.flock(reopened, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(reopened)


def _write_export(tree, root, entries):
    directories = {"": root}
    for relative, data in entries.items():
        parent, _, leaf = relative.rpartition("/")
        route = ""
        for part in parent.split("/") if parent else ():
            child = route + "/" + part if route else part
            if child not in directories:
                directories[child] = tree.mkdir(directories[route], part, 0o755)
            route = child
        tree.write(directories[parent], leaf, data, 0o644)


def _capture(md, parent, leaf, fd, directory, device):
    first = md.stat(parent, leaf)
    identity, mode, uid, _, links, size, _, _, _, flags, _ = first
    need(identity[0] == device and uid == os.geteuid() and flags == 0
         and mode == (stat.S_IFDIR | 0o700 if directory else stat.S_IFREG | 0o600),
         "empty creation stat")
    need(files.names(fd, 1) == [] if directory else links == 1 and size == 0,
         "empty creation shape")
    need(md.stat(fd) == first, "empty creation held stat")
    raw = oracle._metadata(md, fd)
    need(md.stat(fd) == md.stat(parent, leaf) == first, "empty creation changed")
    return _id(identity) + _stamp(files.stamp(raw))


def _payloads():
    binaries = tuple(seed.macho(i) for i in (1, 2, 3))
    template = seed.TEMPLATE.read_bytes()
    plist = template % (b"2.4.7", seed.NUMBER)
    icon = seed.icon()
    rows = tuple((*layout, {1: b"", 2: binaries[layout[2]], 3: plist, 4: icon}[layout[1]])
                 for layout in seed.STAGE_ROWS)
    need(tuple(i for i, row in enumerate(rows) if row[-1]) == FILE_SLOTS
         and all(len(row[-1]) <= 128 << 10 for row in rows), "case 1 short image schedule")
    return template, icon, binaries, rows


def _build_wire(review, vectors, binaries):
    raw = (blob(b"noko-desktop-build/v1") + seed.BUILD_ID + blob(seed.VERSION)
           + struct.pack(">Q", seed.NUMBER) + blob(seed.REVISION)
           + review.source_digest + review.toolchain_digest + struct.pack(">I", 2)
           + blob(b"darwin_arm64") + struct.pack(">I", 4))
    raw += b"".join(blob(name) + value for name, value in review.dependency_digests)
    for role, (leaf, argv, data) in enumerate(zip(seed.LEAVES, vectors, binaries, strict=True)):
        raw += struct.pack(">I", len(argv)) + b"".join(map(blob, argv))
        raw += seed.member_wire((leaf, 2, role, 0o755, data))
    return raw


def _publish_stage(tree, md, ws, store, workspace, build_pin, rows):
    stage = tree.mkdir(ws, b"stage-" + seed.STAGE_ID.hex().encode())
    directories = {b"": stage}
    plan = ((b"Noko.app", 1, 0o755, b""),) + tuple(
        (b"Noko.app/" + name.encode(), kind, mode, data) for name, kind, _, mode, data in rows)
    creation = []
    for path, kind, mode, data in plan:
        parent, _, leaf = path.rpartition(b"/")
        if kind == 1:
            fd = tree.mkdir(directories[parent], leaf)
            directories[path] = fd
            creation.append(_capture(md, directories[parent], leaf, fd, True, workspace.id[0]))
            os.fchmod(fd, mode)
        else:
            fd = tree.file(directories[parent], leaf)
            try:
                creation.append(_capture(md, directories[parent], leaf, fd, False, workspace.id[0]))
                _write_all(fd, data)
                os.fchmod(fd, mode)
            finally:
                os.close(fd)
    row_wire = b"".join(map(seed.member_wire, rows))
    measured_tree = digest(blob(b"noko-desktop-tree/v1") + struct.pack(">I", 8) + row_wire)
    stage_wire = (blob(b"noko-desktop-bundle/v1") + seed.STAGE_ID + build_pin.digest
                  + blob(seed.VERSION) + struct.pack(">QI", seed.NUMBER, 8) + row_wire + measured_tree)
    bundle_pin = seed.wire_pin(seed.STAGE_ID, stage_wire)
    tree.write(stage, b"bundle.record", stage_wire, 0o600)
    seal = check.CREATION_MAGIC + _id(workspace.id) + _pin(bundle_pin) + b"".join(creation)
    tree.write(store, b"stage-metadata-" + seed.STAGE_ID.hex().encode(), seal + digest(seal), 0o400)
    return bundle_pin, measured_tree, tuple(creation)


@dataclass(frozen=True)
class Inputs:
    descriptors: tuple
    baseline: oracle.Baseline
    parent: oracle.ReleaseParent
    inventory: bytes
    vectors: tuple
    env: dict
    build_cut: tuple


def _build_cut(stack, md, ws, workspace, build_pin, binary_data, build_wire):
    leaf = b"build-" + build_pin.generation.hex().encode()
    path = os.fsencode(workspace.path) + b"/" + leaf
    dev = workspace.id[0]
    box = oracle._node(stack, ws, leaf, path, dev, 0o700, True, md)
    names = (b"build.record", *(leaf.encode() for leaf in seed.LEAVES))
    oracle._exact_names(box.fd, names)
    items = []
    for name, mode, data in zip(names, (0o600, 0o755, 0o755, 0o755),
                                (build_wire, *binary_data), strict=True):
        node = oracle._node(stack, box.fd, name, path + b"/" + name, dev, mode, False, md)
        oracle._read(node, 128 << 10, data)
        items.append((node, data))
    oracle._recheck(box, md)
    return box, tuple(items)


def _check_build_cut(cut, baseline):
    box, items = cut
    md = baseline._metadata
    later = (baseline.nodes[0], baseline.nodes[2], *baseline.nodes[5:8])
    for first, stable in zip((box, *(node for node, _ in items)), later, strict=True):
        oracle._recheck(first, md)
        need((first.path, first.stats, first.raw) == (stable.path, stable.stats, stable.raw),
             "build changed since pre-stage inventory")
    oracle._exact_names(box.fd, tuple(node.leaf for node, _ in items))
    for node, data in items:
        oracle._read(node, 128 << 10, data)


def _prepare(stack, tree, fixture, path, md):
    template, icon, binaries, rows = _payloads()
    store, source, tools, release = (tree.mkdir(fixture, leaf) for leaf in
                                       ("run owner", "source export", "toolchain export", "release parent"))
    ws = tree.mkdir(store, "workspace")
    for fd in (store, release):
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    for leaf in ("home", "tmp", "config", "data", "state", "cache"):
        tree.mkdir(fixture, leaf)
    env = {"PATH": "", "LC_ALL": "C", "LANG": "C", "HOME": str(path / "home")}
    env.update({key: str(path / "tmp") for key in ("TMPDIR", "TMP", "TEMP")})
    env.update({"XDG_" + name.upper() + "_HOME": str(path / name)
                for name in ("config", "data", "state", "cache")})
    _write_export(tree, source, seed.SOURCE_FILES)
    _write_export(tree, tools, seed.TOOL_FILES)
    for leaf, data in SENTINELS:
        tree.write(release, leaf, data, 0o600)
    workspace = _root(path / "run owner" / "workspace")
    owner = _root(path / "run owner")
    parent = _root(path / "release parent")
    source_root, tools_root = _root(path / "source export"), _root(path / "toolchain export")
    for fd, root in zip((ws, store, source, tools, release),
                        (workspace, owner, source_root, tools_root, parent), strict=True):
        need(files.identity(os.fstat(fd)) == root.id and md.path(fd) == os.fsencode(root.path),
             "private descriptor root")
    review = check.ReviewedExport(
        source_root, tools_root, seed.fixture_snapshot(seed.SOURCE_FILES),
        seed.fixture_snapshot(seed.TOOL_FILES), seed.REVISION, seed.SOKO, seed.fixture_components(),
        seed.VERSION, 90, seed.NUMBER, b"darwin-arm64", digest(icon), template)
    with ExitStack() as export:
        need(check.inspect_export(export, review, md.no_acl) == review.dependency_digests,
             "synthetic export")
    vectors = check.expected_vectors(workspace.path, tools_root.path, seed.BUILD_ID, seed.VERSION)
    need(vectors == seed.fixture_vectors(Path(workspace.path), Path(tools_root.path))
         and tuple(map(len, vectors)) == (15, 16, 15), "synthetic compiler vectors")
    build_wire = _build_wire(review, vectors, binaries)
    build_pin = seed.wire_pin(seed.BUILD_ID, build_wire)
    build = tree.mkdir(ws, b"build-" + seed.BUILD_ID.hex().encode())
    for leaf, data in zip(seed.LEAVES, binaries, strict=True):
        tree.write(build, leaf, data, 0o755)
    tree.write(build, "build.record", build_wire, 0o600)
    with _work_lock(ws):
        first_build = _build_cut(stack, md, ws, workspace, build_pin, binaries, build_wire)
    bundle_pin, tree_digest, creation = _publish_stage(tree, md, ws, store, workspace, build_pin, rows)
    with _work_lock(ws):
        baseline = stack.enter_context(oracle.hold_source(
            workspace, owner, build_pin, bundle_pin, tree_digest, review, canonical_icon=icon))
        need(baseline.data == tuple(row[-1] or None for row in rows), "planned stage bytes")
        _check_build_cut(first_build, baseline)
        raw_inventory = _inventory(baseline, creation)
        need(_observe_source(baseline) == baseline.bundle, "independent inspection before spawn")
        baseline.recheck(deep=True)
    held_parent = stack.enter_context(oracle.hold_parent(baseline, parent, SENTINELS))
    return Inputs((ws, release, store), baseline, held_parent, raw_inventory, vectors, env, first_build)


def _observe_source(baseline):
    workspace, owner, _, _ = (anchor.root for anchor in baseline.roots)
    return check.observe_source(workspace, owner, baseline.build_pin, baseline.bundle_pin,
                                baseline.bundle.tree, baseline.reviewed)


TEAM = b"TEST123456"
BUNDLE_ID = b"com.tacogips.noko.app"
IDENTITY_REF = b"fixture.identity"
PROFILE_REF = b"fixture.profile"
SIGNING = (b"mode = 'developer-id-plan'\nidentity_ref = '" + IDENTITY_REF + b"'\nteam_id = '"
           + TEAM + b"'\nbundle_id = '" + BUNDLE_ID + b"'\nnotary_profile = '" + PROFILE_REF
           + b"'\ndomains = 'none'\n")
EMPTY_ENTITLEMENTS = (
    b'<?xml version="1.0" encoding="UTF-8"?>\n'
    b'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
    b'<plist version="1.0"><dict/></plist>\n'
)
ASSET = b"noko-app-" + seed.VERSION + b"-darwin-arm64.dmg"
GRANT_SIZE = 255


def _policy(private):
    developer = private + b"/inert developer"
    keychain = private + b"/inert keychain reference"
    tool_paths = (b"/usr/bin/codesign", b"/usr/bin/ditto", developer + b"/notarytool",
                  developer + b"/stapler", b"/usr/sbin/spctl", b"/usr/bin/hdiutil")
    identities = (b"fixture.storage", b"fixture.cli", BUNDLE_ID, BUNDLE_ID, b"fixture.image")
    empty_entitlements = digest(EMPTY_ENTITLEMENTS)
    raw = (b"NOKOIMP1" + digest(b"case 1 inert leaf") + blob(b"Developer ID Application: Synthetic")
           + blob(TEAM) + b"".join(blob(name) + empty_entitlements for name in identities)
           + b"\x01" + blob(b"") * 2 + blob(IDENTITY_REF) + blob(PROFILE_REF)
           + blob(oracle.canonical_path(developer)) + blob(oracle.canonical_path(keychain))
           + _id((1, 10)) + blob(b"fixture-selector") + blob(b"fixture-profile"))
    for index, path in enumerate(tool_paths, 11):
        raw += (blob(oracle.canonical_path(path)) + _id((1, index)) + digest(b"inert fixture " + path)
                + struct.pack(">Q", 1_000_000_000))
    need(len(raw) <= 262144, "policy cap")
    return raw


def _request_tail(inputs, roots, policy_pin):
    base = inputs.baseline
    r = base.reviewed
    raw = (b"".join(map(_root_wire, roots)) + _pin(base.build_pin) + _pin(base.bundle_pin)
           + base.bundle.tree + r.icon_digest + r.source_digest + r.toolchain_digest
           + r.revision + r.soko_revision + blob(r.version)
           + struct.pack(">QQ", r.minimum_build_number, r.build_number) + blob(r.target)
           + b"".join(blob(name) + value for name, value in r.dependency_digests))
    for role, argv in enumerate(inputs.vectors):
        raw += struct.pack(">BI", role, len(argv)) + b"".join(map(blob, argv))
    for row in base.bundle.members:
        raw += (blob(row.name) + struct.pack(">BBHQ", row.kind, row.role, row.mode, row.size)
                + row.digest)
    return raw + policy_pin + blob(SIGNING) + blob(ASSET) + b"\x1f"


@dataclass(frozen=True)
class Projection:
    inspect: bytes
    words: tuple
    request: bytes
    policy: bytes
    request_pin: bytes
    policy_pin: bytes
    channel: bytes
    child: bytes
    nonce: bytes
    request_deadline: int
    grant_deadline: int
    size: int

    def issue(self, inputs):
        # Only after the separately checked inventory and inspected rows.
        base = inputs.baseline
        need(0 < len(self.request) <= 524288 and 0 < len(self.policy) <= 262144,
             "request or policy cap")
        roots = (*[anchor.root for anchor in base.roots], inputs.parent.anchor.root)
        need(self.request[:9] == b"NOKOIMR1\x01"
             and self.request[57:65] == struct.pack(">Q", self.request_deadline)
             and self.request[65:] == _request_tail(inputs, roots, self.policy_pin)
             and digest(self.request) == self.request_pin and digest(self.policy) == self.policy_pin,
             "final request or policy binding")
        grant = (b"\x01\x01" + self.request[9:41] + self.nonce + self.request[41:57] + bytes(16)
                 + self.request_pin + self.policy_pin + bytes(32)
                 + _id(base.roots[0].root.id) + _id(base.roots[1].root.id)
                 + _id(inputs.parent.anchor.root.id) + bytes(20)
                 + b"\x1f" + struct.pack(">Q", self.grant_deadline))
        need(len(grant) == GRANT_SIZE, "grant width")
        open_bytes = (b"NOKOIMA1\x01" + self.channel + self.child
                      + digest(b"".join(word + b"\0" for word in self.words))
                      + grant + blob(self.request) + blob(self.policy))
        body = blob(open_bytes) + self.request_pin + self.policy_pin + b"".join(map(blob, self.words))
        need(0 < len(open_bytes) <= 1048576
             and len(body) == self.size == len(open_bytes) + 385 <= 1048961,
             "projected input size")
        return grant, body


def _projection(inputs, attempt, private):
    used = {attempt}
    caller, run, channel, child, nonce = (_fresh(used) for _ in range(5))
    base = inputs.baseline
    parent = inputs.parent.anchor.root
    roots = (*[anchor.root for anchor in base.roots], parent)
    candidate = os.fsencode(parent.path) + b"/candidate-" + attempt.hex().encode()
    work = os.fsencode(parent.path) + b"/work-" + nonce.hex().encode()
    for suffix in (b"", b"/SOURCE", b"/SOURCE/Noko.app",
                   *(b"/SOURCE/Noko.app/" + row[0] for row in oracle.INVENTORY[1:]),
                   b"/" + ASSET, b"/" + ASSET + b".sha256", b"/image.record", b"/Casks/noko-app.rb"):
        oracle.canonical_path(candidate + suffix)
    for suffix in (b"", b"/archive.zip", b"/empty.plist", b"/mount"):
        oracle.canonical_path(work + suffix)
    policy = _policy(private)
    policy_pin = digest(policy)
    request_deadline = clock_ns() + TIMEOUT_NS
    grant_deadline = request_deadline - 1_000_000_000
    request = (b"NOKOIMR1\x01" + caller + run + attempt + struct.pack(">Q", request_deadline)
               + _request_tail(inputs, roots, policy_pin))
    need(0 < len(request) <= 524288 and 0 < len(policy) <= 262144, "request or policy cap")
    request_pin = digest(request)
    pin_word = lambda pin: pin.generation.hex().encode() + b":" + pin.digest.hex().encode()
    words = (b"produce", b"--build", pin_word(base.build_pin), b"--bundle", pin_word(base.bundle_pin),
             b"--request", request_pin.hex().encode())
    need(tuple(map(len, words)) == oracle.WORD_LENGTHS, "produce word widths")
    size = (4 + 9 + 16 + 16 + 32 + GRANT_SIZE + 4 + len(request) + 4 + len(policy)
            + 64 + 4 * 7 + sum(oracle.WORD_LENGTHS))
    inspect = (b"".join(map(_root_wire, roots)) + _pin(base.build_pin) + _pin(base.bundle_pin)
               + base.bundle.tree + inputs.inventory)
    return Projection(inspect, words, request, policy, request_pin, policy_pin, channel, child,
                      nonce, request_deadline, grant_deadline, size)


@dataclass(frozen=True)
class Record:
    code: int
    phase: int
    step: int
    ordinal: int


@dataclass(frozen=True)
class Exchange:
    kind: int
    call: str
    step: str | None = None
    view: int | None = None
    index: int | None = None
    batch: tuple[Record, ...] = ()


def _part_count(total):
    need(type(total) is int and 0 < total <= 1048961, "projected total")
    return (total + 262143) // 262144


def _part_reply(body, offset, request):
    need(request == struct.pack(">I", offset), "projected request offset")
    _part_count(len(body))
    need(0 <= offset < len(body) and offset % 262144 == 0, "projected reply offset")
    return struct.pack(">II", len(body), offset) + body[offset:offset + 262144]


def _plan(parts):
    need(type(parts) is int and 1 <= parts <= 5, "projected part count")
    plan = [Exchange(1, "inspect_inputs"), Exchange(2, "inventory_compare"),
            Exchange(2, "inspect_staged_compare")]
    plan.extend([Exchange(3, "projected_inputs")] * parts)
    ordinals = [0] * len(WORKER_CALLS)
    active = {}
    batch = []

    def enter(code, step):
        ordinals[code] += 1
        record = Record(code, 0, step, ordinals[code])
        active[code] = record
        batch.append(record)

    def leave(code):
        record = active.pop(code)
        batch.append(Record(code, 1, record.step, record.ordinal))

    def pair(code, step):
        enter(code, step)
        leave(code)

    def exchange(kind, name, step):
        plan.append(Exchange(kind, name, STEP_NAMES[step], batch=tuple(batch)))
        batch.clear()

    for code in range(1, 23):
        pair(code, 0)
    enter(23, 1)
    exchange(4, "consume", 1)
    leave(23)
    for step, code, samples, view in ((2, 24, 6, 1), (7, 24, 6, 2),
                                      (8, 27, 152, None), (8, 28, 39, 3)):
        if code == 28:
            pair(36, step)
        enter(code, step)
        for _ in range(samples):
            enter(32, step)
            exchange(5, "current", step)
            leave(32)
        leave(code)
        enter(34, step)
        exchange(5, "direct_current", step)
        leave(34)
        if view in (1, 2):
            enter(35, step)
            pair(25, step)
            leave(35)
            if view == 2:
                pair(26, step)
        name = {1: "read_observation", 2: "read_observation", None: "disk_observation",
                3: "walk_observation"}[view]
        plan.append(Exchange(6, name, STEP_NAMES[step], view))
        if view is not None:
            plan.extend(Exchange(7, "member_bytes", STEP_NAMES[step], view, i) for i in FILE_SLOTS)
    pair(37, 8)
    pair(38, 8)
    enter(29, 8)
    for _ in range(33):
        enter(33, 8)
        exchange(8, "containment_permission", 8)
        leave(33)
    leave(29)
    pair(30, 8)
    for _ in range(3):
        pair(31, 8)
    exchange(9, "final_result", 0)
    need(not active and len(plan) == 264 + parts and sum(ordinals) == 280, "case 1 plan shape")
    return tuple(plan)


def _outcome(raw):
    need(len(raw) == 3, "outcome width")
    status, primary, cleanup = raw
    need(1 <= status <= 4 and primary < len(ERRORS) and cleanup < len(ERRORS),
         "outcome enum")
    need((status == 1 and primary == cleanup == 0)
         or (status in (2, 3) and primary != 0 and cleanup == 0)
         or (status == 4 and (primary != 0 or cleanup != 0)), "inconsistent outcome errors")
    return dict(status=("Complete", "Refused", "Failed", "Unknown")[status - 1],
                primary=ERRORS[primary], cleanup=ERRORS[cleanup])


def _record_result(record, raw):
    if not record.phase:
        need(raw == bytes(3), "entry result")
        return None
    if record.code in DECISION_CALLS:
        decision, primary, cleanup = raw
        need(1 <= decision <= len(DECISIONS) and primary < len(ERRORS)
             and cleanup < len(ERRORS), "decision enum")
        return dict(status=DECISIONS[decision - 1], primary=ERRORS[primary], cleanup=ERRORS[cleanup])
    return _outcome(raw)


def _event(call, phase, step, ordinal, result=None):
    return dict(call=call, phase=phase, step=step, ordinal=ordinal, result=result)


def _worker_event(record, result):
    return _event(WORKER_CALLS[record.code], "return" if record.phase else "entry",
                  STEP_NAMES[record.step], record.ordinal, result)


def _planned_events(plan):
    events = []
    for ordinal, exchange in enumerate(plan, 1):
        for record in exchange.batch:
            result = (_record_result(record, COMPLETE)
                      if record.phase else None)
            events.append(_worker_event(record, result))
        events.append(_event(exchange.call, "entry", exchange.step, ordinal))
        result = _outcome(COMPLETE) if exchange.kind in (4, 5, 8, 9) else None
        events.append(_event(exchange.call, "return", exchange.step, ordinal, result))
    return tuple(events)


def _batch_record(body, offset):
    need(len(body) - offset >= 11, "worker record width")
    code, phase, step, ordinal, status, primary, cleanup, publication = struct.unpack_from(
        ">BBBIBBBB", body, offset)
    need(0 < code < len(WORKER_CALLS) and phase in (0, 1) and step in STEP_NAMES,
         "worker record tag")
    end = offset + 11
    extension = None
    if phase and code in (32, 34):
        need(len(body) - end >= 19, "current return extension width")
        after, now = struct.unpack_from(">QQ", body, end)
        extension = (after, now, body[end + 16:end + 19])
        end += 19
    return end, Record(code, phase, step, ordinal), bytes((status, primary, cleanup)), publication, extension


@dataclass
class CurrentCut:
    record: Record
    sequence: int
    grant: bytes
    before: int
    high_water: int
    previous: int
    sample: dict
    now: int | None = None
    second: int | None = None
    owner_result: bytes | None = None
    written: bool = False


def _trace(prefix):
    return dict(prefix=list(prefix), guard=None, stop=None, last=None, consumed=0,
                outcome=None, containment=None, close=None, traps=0, laterEvidenceEmpty=None,
                remaining=[], fenced=[])


def _evidence(attempt, verdict="failed", reason=""):
    return dict(schema=1, id="1", mode="synthetic", route="direct", path="empty",
                attempt=attempt.hex(), verdict=verdict, reason=reason, expected=_trace(()),
                actual=_trace(()), faults=[], samples=[], members=[], nodes=[], commands=[],
                decoyStarts=0, handlesBefore=None, handlesAfter=None, leakedBytes=None,
                badMemory=None, locksHeld=False, isolated=False, delayedComparison="unavailable",
                mutants=[])


def _node_evidence(view, name, identity, stamp, equal, distinct=None):
    return dict(view=view, name=os.fsdecode(name), device=str(identity[0]), inode=str(identity[1]),
                stampTag=stamp[0], stampHash=stamp[1].hex(), identityEqual=equal,
                stampEqual=equal, statEqual=equal, distinct=distinct)


def _original_nodes(evidence, view, baseline):
    for anchor in baseline.roots:
        evidence["nodes"].append(_node_evidence(view + ":named+held", anchor.root.path,
                                                anchor.root.id, files.stamp(anchor.raw), True))
    for node in baseline.nodes:
        evidence["nodes"].append(_node_evidence(view + ":named+held", node.path, node.id, node.stamp, True))


def _parent_nodes(evidence, view, parent):
    anchor = parent.anchor
    evidence["nodes"].append(_node_evidence(view + ":named+held", anchor.root.path, anchor.root.id,
                                            files.stamp(anchor.raw), True, True))
    for node, _ in parent.sentinels:
        evidence["nodes"].append(_node_evidence(view + ":named+held", node.path, node.id,
                                                node.stamp, True, True))


def _member_sink(evidence, view, rows):
    def observed(index, length, hashed, equal):
        evidence["members"].append(dict(view=view, index=index, name=os.fsdecode(rows[index].name),
                                         length=str(length), digest=hashed.hex(), bytesEqual=equal))
    return observed


def _original_members(evidence, view, baseline):
    record = _member_sink(evidence, view, baseline.bundle.members)
    for index in FILE_SLOTS:
        data = baseline.data[index]
        record(index, len(data), digest(data), True)


def _copy_evidence(evidence, view, disk, compared):
    for path, stats, stamp in disk.nodes:
        evidence["nodes"].append(_node_evidence(view + ":named+held", path, stats[0], stamp, compared, True))
    record = _member_sink(evidence, view, disk.members)
    for index in FILE_SLOTS:
        row = disk.members[index]
        record(index, row.size, row.digest, True)


@dataclass
class Log:
    fd: int
    output: object
    size: int = 0
    overflow: bool = False
    error: bool = False

    def drain(self):
        try:
            data = os.read(self.fd, 65536)
        except (BlockingIOError, InterruptedError):
            return False
        if not data:
            return True
        available = LOG_CAP - self.size
        self.overflow |= len(data) > available
        kept = data[:available]
        if not self.error:
            try:
                _write_all(self.output.fileno(), kept)
                self.size += len(kept)
            except (OSError, ReaderError):
                self.error = True
        return False


def _single_success(stdout, stderr, status):
    need(status == 0, "driver exit status")
    need(all(not stream or stream.endswith(b"\n") for stream in (stdout, stderr)),
         "incomplete driver log line")
    clean = re.sub(rb"\x1b\[[0-9;]*m", b"", stdout + b"\n" + stderr).replace(b"\r\n", b"\n")
    duration = rb"(?:[0-9]+(?:\.[0-9]+)?(?:ns|\xc2\xb5s|ms|s|m|h))+"
    report = rb"Finished 1 test in " + duration + rb"\. The test was successful\."
    need(len(re.findall(rb"Finished [0-9]+ test", clean)) == 1
         and any(re.fullmatch(report, line) for line in clean.splitlines()), "driver test selection or report")
    need(not re.search(rb"Memory failure|\+\+\+ (?:leak|bad free)|\b[0-9]+ tests? failed\.|"
                       rb"\bAll tests failed\.|\bThe test failed\.|"
                       rb"\btests? (?:was|were) left undone|^ - (?:\w+\.)+\w+(?:[ \t]|$)",
                       clean, re.M), "driver failure or bad memory report")


class Driver:
    def __init__(self, endpoint, logs, deadline, command):
        self.endpoint = endpoint
        self.logs = {log.fd: log for log in logs}
        self.deadline = self.cutoff = deadline
        self.command = command
        self.pid = None
        self.exit = None
        self.stopping = False

    def begin_exchange(self):
        self.cutoff = min(self.deadline, clock_ns() + EXCHANGE_NS)

    def _io_ready(self, mask, deadline=None, *, strict=True):
        if deadline is None:
            deadline = self.cutoff
        poll = select.poll()
        for fd in self.logs:
            poll.register(fd, select.POLLIN)
        if mask:
            poll.register(self.endpoint.fileno(), mask)
        while True:
            left = deadline - clock_ns()
            need(left > 0, "driver deadline")
            try:
                ready = poll.poll(min(left // 1_000_000, 20))
            except InterruptedError:
                continue
            need(clock_ns() < deadline, "driver deadline")
            for fd, flags in ready:
                if fd in self.logs:
                    log = self.logs[fd]
                    if log.drain():
                        del self.logs[fd]
                        poll.unregister(fd)
                    need(not strict or not (log.overflow or log.error), "driver log overflow or write failure")
                elif fd == self.endpoint.fileno():
                    need(not flags & select.POLLNVAL, "driver socket descriptor")
            if not mask or any(fd == self.endpoint.fileno() for fd, _ in ready):
                return

    def read(self, size):
        while True:
            self._io_ready(select.POLLIN)
            try:
                data, ancillary, flags, _ = self.endpoint.recvmsg(size, socket.CMSG_SPACE(4 * 16))
            except (BlockingIOError, InterruptedError):
                continue
            # Python has custody of received rights even on a bad frame.
            with ExitStack() as rights:
                for level, kind, control in ancillary:
                    if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                        for (fd,) in struct.iter_unpack("=i", control[:len(control) // 4 * 4]):
                            rights.callback(os.close, fd)
                need(not ancillary and not flags & (socket.MSG_CTRUNC | socket.MSG_TRUNC),
                     "driver ancillary data or truncation")
            need(clock_ns() < self.cutoff, "driver read cutoff")
            return data

    def write(self, data):
        pending = memoryview(data)
        while pending:
            self._io_ready(select.POLLOUT)
            try:
                count = self.endpoint.send(pending)
            except (BlockingIOError, InterruptedError):
                continue
            need(count > 0, "driver socket write progress")
            pending = pending[count:]

    def check_cutoff(self):
        need(clock_ns() < self.cutoff, "driver write cutoff")

    def _collect(self, options):
        if self.pid is not None:
            while True:
                try:
                    pid, status = os.waitpid(self.pid, options)
                    break
                except InterruptedError:
                    continue
            if pid:
                self.pid = None
                self.exit = os.waitstatus_to_exitcode(status)
                self.command["exit"] = self.exit

    def wait(self):
        while self.pid is not None or self.logs:
            self._collect(os.WNOHANG)
            if self.pid is not None or self.logs:
                self._io_ready(0, self.deadline)

    def stop(self):
        if self.stopping:
            return
        self.stopping = True
        until = clock_ns() + 2_000_000_000
        try:
            if self.pid is not None:
                try:
                    self.endpoint.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                try:
                    os.kill(self.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            while self.logs:
                self._io_ready(0, until, strict=False)
        finally:
            self._collect(0)


def _assert_no_inheritable():
    for leaf in os.listdir("/dev/fd"):
        if leaf.isdecimal() and int(leaf) > 2:
            try:
                inherited = os.get_inheritable(int(leaf))
            except OSError as exc:
                # The descriptor used by listdir is closed before it returns.
                if exc.errno != errno.EBADF:
                    raise
            else:
                need(not inherited, "unrelated inheritable descriptor")


@contextmanager
def _driver(driver, driver_fd, inputs, deadline, command, base_fd, logs_leaf, evidence):
    def emergency_stop(control):
        try:
            control.stop()
        except (Exception, KeyboardInterrupt) as exc:
            _append_failure(evidence, exc, "emergency child teardown")

    with ExitStack() as stack:
        log_dir = os.open(logs_leaf, oracle.OPEN_DIR, dir_fd=base_fd)
        stack.callback(os.close, log_dir)
        logs, writes = [], []
        with ExitStack() as spawn:
            endpoint, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
            stack.enter_context(endpoint)
            spawn.enter_context(child)
            endpoint.setblocking(False)
            endpoint.setsockopt(socket.SOL_SOCKET, getattr(socket, "SO_NOSIGPIPE", 0x1022), 1)
            for leaf in (b"stdout.log", b"stderr.log"):
                logfd = os.open(leaf, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                                0o600, dir_fd=log_dir)
                output = stack.enter_context(os.fdopen(logfd, "r+b", buffering=0))
                read_fd, write_fd = os.pipe()
                stack.callback(os.close, read_fd)
                spawn.callback(os.close, write_fd)
                os.set_blocking(read_fd, False)
                logs.append(Log(read_fd, output))
                writes.append(write_fd)
            devnull = os.open(os.devnull, os.O_RDONLY | os.O_CLOEXEC)
            spawn.callback(os.close, devnull)
            ws, release, store = inputs.descriptors
            actions = []
            for destination, source in enumerate((devnull, *writes, ws, release, child.fileno(), store)):
                copy = fcntl.fcntl(source, fcntl.F_DUPFD_CLOEXEC, 20)
                spawn.callback(os.close, copy)
                actions.append((os.POSIX_SPAWN_DUP2, copy, destination))
                actions.append((os.POSIX_SPAWN_CLOSE, copy))
            control = Driver(endpoint, logs, deadline, command)
            # Register cleanup before spawn so even a failing post-spawn close reaps.
            stack.callback(emergency_stop, control)
            _assert_no_inheritable()
            info = os.fstat(driver_fd)
            need(files.stable(driver.lstat()) == files.stable(info), "driver changed before spawn")
            need(clock_ns() < deadline, "driver spawn deadline")
            control.pid = os.posix_spawn(str(driver), command["argv"], inputs.env, file_actions=actions)
        try:
            yield control
            need(control.pid is None and not control.logs, "driver wait and log EOF")
        finally:
            emergency_stop(control)
            complete = not control.logs and control.pid is None
            for log in logs:
                try:
                    os.fsync(log.output.fileno())
                    need(not (log.overflow or log.error), "incomplete driver log")
                except (Exception, KeyboardInterrupt) as exc:
                    complete = False
                    _append_failure(evidence, exc, "driver log sync")
            try:
                if complete and control.exit == 0:
                    texts = []
                    for log in logs:
                        log.output.seek(0)
                        texts.append(oracle.read_exact(log.output.read, log.size))
                    _single_success(*texts, control.exit)
            except (Exception, KeyboardInterrupt) as exc:
                _append_failure(evidence, exc, "driver runner report")
            finally:
                for log in logs:
                    try:
                        log.output.close()
                    except (Exception, KeyboardInterrupt) as exc:
                        complete = False
                        _append_failure(evidence, exc, "driver log close")
            command["complete"] = complete


class Session:
    def __init__(self, driver, inputs, projection, plan, transcript, attempt, evidence):
        self.driver = driver
        self.inputs = inputs
        self.projection = projection
        self.plan = plan
        self.attempt = attempt
        self.evidence = evidence
        self.actual = evidence["actual"]
        self.transcript = transcript
        self.binding = oracle.binding(attempt, CASE_ONE.id)
        self.at = self.previous = self.high_water = 0
        self.control = self.data = self.parts = self.containment = 0
        self.grant = None
        self.first_copy = None
        self.copy_compared = False
        self.spent = False
        self.poisoned = False
        self.returns = {}
        self.records = []
        self.cuts = []
        self.pending_current = None
        self.report = None
        self.first_primary = self.first_cleanup = None

    def event(self, call, phase, step, result=None):
        actual = _event(call, phase, step, self.at + 1, result)
        self.actual["prefix"].append(actual)
        self.transcript.event(actual)

    def _retain_return(self, record, raw, result):
        key = record.code, record.ordinal
        self.returns.setdefault(key, raw)
        if self.first_primary is None and result["primary"] != "None":
            self.first_primary = (key, result["primary"])
        if self.first_cleanup is None and result["cleanup"] != "None":
            self.first_cleanup = (key, result["cleanup"])
        if key in REPORT_RETURNS:
            if record.code in (28, 29, 30):
                field = {28: "outcome", 29: "containment", 30: "close"}[record.code]
                if self.actual[field] is None:
                    self.actual[field] = dict(result)
            if raw == COMPLETE and record.code in (24, 27, 28):
                self.actual["last"] = STEP_NAMES[record.step]

    def _delivery(self, record, raw, extension):
        cut = self.pending_current
        need(cut is not None and cut.written
             and record == Record(cut.record.code, 1, cut.record.step, cut.record.ordinal)
             and cut.sequence < self.at + 1, "current return without request")
        after, echoed, owner_result = extension
        sample = cut.sample
        sample["after"] = str(after)
        delivered = _outcome(raw)
        sample["deliveredResult"] = delivered
        if raw != COMPLETE:
            # The worker contract validates empty grant and zero time on veto.
            sample.update(deliveredGrant="", deliveredNow="0")
        need(echoed == cut.now and owner_result == cut.owner_result,
             "current owner echo")
        oracle.check_current(cut.before, echoed, after, cut.previous,
                             self.projection.grant_deadline, self.projection.request_deadline)
        need(cut.high_water <= cut.before and cut.second <= after, "native after clock cut")
        self.high_water = max(self.high_water, after)
        if raw == COMPLETE:
            # Compact success represents actual operands checked by the worker.
            sample.update(deliveredGrant=digest(cut.grant).hex(), deliveredNow=str(echoed))
        self.pending_current = None

    def _batch(self, body, expected):
        need(body and 1 <= body[0] <= 64, "worker batch count")
        failure = None if body[0] == len(expected) else ReaderError("worker batch schedule count")
        offset = 1
        for index in range(body[0]):
            try:
                offset, record, raw, publication, extension = _batch_record(body, offset)
            except ReaderError as exc:
                failure = failure or exc
                break
            self.records.append((record, raw, publication, extension))
            try:
                result = _record_result(record, raw)
                actual = _worker_event(record, result)
                self.actual["prefix"].append(actual)
                if record.phase:
                    self._retain_return(record, raw, result)
                if failure is not None:
                    continue

                if extension is not None and record == expected[index] and raw != COMPLETE:
                    self._delivery(record, raw, extension)

                def check_record():
                    need(record == expected[index], "worker record schedule")
                    if extension is not None:
                        self._delivery(record, raw, extension)
                    need(publication == int(record.phase and record.code in DECISION_CALLS),
                         "worker publication")
                    if record.phase:
                        need(raw == COMPLETE, "worker return refused")

                self.transcript.event(actual, prefix_check=check_record)
            except ReaderError as exc:
                if failure is None:
                    failure = exc
                    self.actual["guard"] = WORKER_CALLS[record.code]
        if failure is not None:
            self.actual["guard"] = self.actual["guard"] or "worker_batch"
            raise failure
        return body[offset:]

    def request(self, validate):
        need(not self.poisoned, "failed fixture session")
        entry = self.plan[self.at]

        def received(body):
            try:
                if entry.batch:
                    body = self._batch(body, entry.batch)
            except ReaderError:
                self.actual["prefix"].append(_event(entry.call, "entry", entry.step, self.at + 1))
                raise
            self.event(entry.call, "entry", entry.step)
            validate(body)

        try:
            self.driver.begin_exchange()
            self.control += entry.kind != 7
            self.data += entry.kind == 7
            self.transcript.request(self.driver.read, entry.kind, received)
        except (Exception, KeyboardInterrupt):
            self.poisoned = True
            self.actual["guard"] = self.actual["guard"] or entry.call
            raise

    def reply(self, payload=b"", result=None):
        need(not self.poisoned, "failed fixture session")
        entry = self.plan[self.at]
        frame = oracle.Frame(self.at + 1, entry.kind, self.binding + payload)
        try:
            self.transcript.reply(frame, lambda body: need(body == payload, "fixture reply body"))
            self.driver.write(oracle.encode_frame(frame))
            if entry.kind == 5:
                self.pending_current.written = True
            self.event(entry.call, "return", entry.step, result)
            self.driver.check_cutoff()
        except (Exception, KeyboardInterrupt):
            self.poisoned = True
            self.actual["guard"] = self.actual["guard"] or entry.call
            raise
        self.at += 1

    @staticmethod
    def exact(expected):
        return lambda raw: need(raw == expected, "fixture request body mismatch")

    def empty(self, reply=b""):
        self.request(self.exact(b""))
        self.reply(reply)

    def current_custody(self, *, deep=False, label=None):
        baseline, parent = self.inputs.baseline, self.inputs.parent
        ws, release, store = self.inputs.descriptors
        need(files.identity(os.fstat(ws)) == baseline.roots[0].root.id
             and files.identity(os.fstat(release)) == parent.anchor.root.id
             and files.identity(os.fstat(store)) == baseline.roots[1].root.id,
             "passed owner descriptor custody")
        try:
            _require_locked(release)
            _require_locked(store)
        except (ReaderError, OSError):
            self.evidence["locksHeld"] = False
            raise
        baseline.recheck(deep=deep)
        oracle._current_root(parent.anchor, baseline._metadata)
        for node, data in parent.sentinels:
            oracle._read(node, oracle.RECORD_CAP, data)
            oracle._recheck(node, baseline._metadata)
        if label is not None:
            _original_nodes(self.evidence, label, baseline)
            _parent_nodes(self.evidence, label, parent)

    def consume(self):
        boundary = bytes([STEPS["Produce_Grant"]]) + self.projection.channel + self.projection.child + self.grant

        def validate(raw):
            self.exact(boundary)(raw)
            need(self.returns.get((22, 1)) == COMPLETE, "consume before owner open return")
            self.current_custody(deep=True)
            oracle.check_contained(self.inputs.baseline, self.inputs.parent)
            now = clock_ns()
            need(0 < now < self.projection.grant_deadline <= self.projection.request_deadline
                 and not self.spent, "consume custody or deadline")
            self.high_water = now
            self.spent = True
            self.actual["consumed"] = 1

        self.request(validate)
        self.reply(boundary + COMPLETE, _outcome(COMPLETE))

    def containment_permission(self):
        boundary = bytes([STEPS["Private_Copy"]]) + self.grant

        def validate(raw):
            self.exact(boundary)(raw)
            need(self.spent and self.pending_current is None, "containment without consumed boundary")
            self.current_custody(label=f"containment:{self.at + 1}")
            now = clock_ns()
            need(0 < now and self.high_water <= now < self.projection.grant_deadline
                 <= self.projection.request_deadline, "containment deadline or rollback")
            self.high_water = now

        self.request(validate)
        self.reply(boundary + COMPLETE, _outcome(COMPLETE))
        self.containment += 1

    def current(self, entry):
        def validate(body):
            boundary = bytes([STEPS[entry.step]]) + self.grant
            need(len(body) == 264, "current body width")
            record = entry.batch[-1]
            before = struct.unpack_from(">Q", body, 256)[0]
            observed_grant = body[1:256]
            sample = dict(event=len(self.actual["prefix"]) - 2, owner="fixture", custody="unavailable",
                          before=str(before), now=None, after=None, grant=digest(observed_grant).hex(),
                          grantDeadline=str(self.projection.grant_deadline),
                          requestDeadline=str(self.projection.request_deadline),
                          ownerResult=_outcome(b"\x02\x0e\0"), deliveredGrant=None,
                          deliveredNow=None, deliveredResult=None)
            cut = CurrentCut(record, self.at + 1, observed_grant, before,
                             self.high_water, self.previous, sample)
            self.cuts.append(cut)
            self.evidence["samples"].append(sample)
            need(body[:256] == boundary, "current boundary or grant")
            need(self.spent and self.pending_current is None, "current before consume or return")
            self.pending_current = cut
            try:
                self.current_custody(label=f"{entry.call}:{cut.sequence}")
            except (ReaderError, OSError):
                sample["custody"] = "failed"
                raise
            sample["custody"] = "matched"
            cut.now = clock_ns()
            sample["now"] = str(cut.now)
            cut.second = clock_ns()
            self.high_water = max(self.high_water, cut.now, cut.second)
            if cut.second >= self.projection.grant_deadline:
                sample["ownerResult"] = _outcome(b"\x02\x13\0")
            need(cut.high_water <= before, "native before clock rollback")
            oracle.check_current(before, cut.now, cut.second, cut.previous,
                                 self.projection.grant_deadline, self.projection.request_deadline)
            self.previous = cut.now
            cut.owner_result = COMPLETE
            sample["ownerResult"] = _outcome(cut.owner_result)

        self.request(validate)
        cut = self.pending_current
        self.reply(bytes([cut.record.step]) + cut.grant + struct.pack(">Q", cut.now)
                   + cut.owner_result, _outcome(cut.owner_result))

    def _chunks(self, view):
        base = self.inputs.baseline
        for index in FILE_SLOTS:
            entry = self.plan[self.at]
            need((entry.kind, entry.view, entry.index) == (7, view, index), "chunk plan")
            chunk = None

            def validate(body):
                nonlocal chunk
                chunk = oracle.decode_chunk(body)
                if ((chunk.view, chunk.index, chunk.offset, len(chunk.data))
                        != (view, index, 0, len(base.data[index]))):
                    _member_sink(self.evidence, f"unexpected-view-{chunk.view}", base.bundle.members)(
                        chunk.index, len(chunk.data), digest(chunk.data), False)
                    raise ReaderError("chunk placement or length")

            self.request(validate)
            yield chunk
            # The last reply belongs to the caller, after oracle iterator EOF,
            # byte/metadata checks on both disks, and the final held comparisons.
            if index != FILE_SLOTS[-1]:
                self.reply()

    def observe(self, entry):
        base, parent = self.inputs.baseline, self.inputs.parent
        if entry.view is None:
            def disk(body):
                self.exact(b"")(body)
                self.current_custody(deep=True)
                self.first_copy = oracle.observe_copy(base, parent, self.attempt)
                _copy_evidence(self.evidence, "copy-first", self.first_copy, None)
            self.request(disk)
            self.reply()
            return

        chunks = self._chunks(entry.view)
        observed = None

        def header(body):
            nonlocal observed
            if entry.view == 3:
                need(self.first_copy is not None, "walk before disk-only observation")
                need(len(body) == 569, "walk observation width")
                observed = oracle.decode_walk_header(body, chunks)
                need((observed.root, observed.members) ==
                     (self.first_copy.root, base.bundle.members), "walk observation header")
            else:
                need(len(body) == 799, "source observation width")
                observed = oracle.decode_source_header(body, entry.view, chunks)
                need((observed.build, observed.bundle, observed.revision, observed.target,
                      observed.description) == (base.build_pin, base.bundle_pin, base.reviewed.revision,
                                                base.reviewed.target, base.bundle), "source observation header")

        self.request(header)
        self.reply()
        sink = _member_sink(self.evidence, "walk" if entry.view == 3 else f"read-{entry.view}",
                            base.bundle.members)
        if entry.view == 3:
            oracle.compare_copy(base, parent, self.attempt, observed, first=self.first_copy,
                                observed_member=sink)
            # compare_copy independently reopens the named tree, reads each member,
            # and requires equality to every first-disk witness before returning.
            _copy_evidence(self.evidence, "copy-second", self.first_copy, True)
            self.copy_compared = True
        else:
            oracle.compare_source(base, observed, entry.view, observed_member=sink)
        self.current_custody(deep=True)
        _original_nodes(self.evidence, "walk" if entry.view == 3 else f"read-{entry.view}", base)
        self.reply()

    def final(self, body):
        need(len(body) == 68, "final result width")
        raw = tuple(body[i:i + 3] for i in range(0, 21, 3))
        consumed, traps, last, flags, bad_memory, before, after, leaked = struct.unpack_from(
            ">IIBBBIIQ", body, 21)
        control, data, parts, containment, latch = struct.unpack_from(">IIIIB", body, 51)
        self.report = (raw, consumed, traps, last, flags, bad_memory, before, after, leaked,
                       body[48:51], control, data, parts, containment, latch)
        self.evidence.update(handlesBefore=before, handlesAfter=after, leakedBytes=str(leaked),
                             badMemory=bool(bad_memory) if bad_memory in (0, 1) else None)
        need(bad_memory in (0, 1) and latch in (0, 1) and last in STEP_NAMES, "terminal enum")
        outcomes = tuple(map(_outcome, raw))
        completion = _outcome(body[48:51])
        need(tuple(self.returns.get(key) for key in REPORT_RETURNS) == raw,
             "terminal outcome changed after raw return")
        need(all(result == _outcome(COMPLETE) for result in (*outcomes, completion)),
             "terminal outcome or completion")
        need(consumed == self.actual["consumed"] == latch == int(self.spent) == 1,
             "terminal consume count or latch")
        planned = Counter(record.code for entry in self.plan for record in entry.batch if not record.phase)
        entered = Counter(record.code for record, _, _, _ in self.records if not record.phase)
        returned = Counter(record.code for record, _, _, _ in self.records if record.phase)
        self.actual["traps"] = sum((entered - planned).values())
        need(traps == self.actual["traps"] == 0 and entered == returned == planned
             and len(self.records) == 560 and STEP_NAMES[last] == self.actual["last"] and last == 8,
             "terminal forward inventory")
        need(flags == REPORT_FLAGS and self.copy_compared, "terminal observation flags")
        need((before, after, leaked, bad_memory) == (7, 7, 0, 0), "terminal resource counts")
        expected_parts = _part_count(self.projection.size)
        need(control == self.control == 249 + expected_parts and data == self.data == 15
             and parts == self.parts == expected_parts and containment == self.containment == 33
             and self.at + 1 == control + data, "terminal exchange counters")
        need(self.pending_current is None and len(self.cuts) == 207
             and all(cut.written and cut.sample["deliveredResult"] == _outcome(COMPLETE)
                     for cut in self.cuts), "terminal current deliveries")
        oracle.check_contained(self.inputs.baseline, self.inputs.parent)
        self.actual["remaining"] = ["sentinel"]
        self.current_custody(deep=True)
        self.actual["laterEvidenceEmpty"] = bool(flags & 8)

    def finish(self):
        need(not self.poisoned and self.at == len(self.plan), "fixture final reply missing")
        try:
            self.driver.begin_exchange()
            self.driver.endpoint.shutdown(socket.SHUT_WR)
            self.transcript.finish(self.driver.read)
            self.driver.wait()
            need(self.driver.exit == 0, "driver exit status")
        except (Exception, KeyboardInterrupt):
            self.poisoned = True
            self.actual["guard"] = self.actual["guard"] or "driver_closure"
            raise

    def exchange(self):
        base = self.inputs.baseline
        self.empty(self.projection.inspect)

        def inventory(raw):
            self.exact(self.inputs.inventory)(raw)
            self.current_custody(deep=True)
            _original_nodes(self.evidence, "inventory-agreement", base)

        self.request(inventory)
        self.reply()

        def inspect(raw):
            need(len(raw) == 645 and oracle.decode_inspected(raw) == base.bundle,
                 "native inspected rows")
            with _work_lock(self.inputs.descriptors[0]):
                self.current_custody(deep=True)
                need(_observe_source(base) == base.bundle, "independent staged inspection")
                _check_build_cut(self.inputs.build_cut, base)
                _original_nodes(self.evidence, "inspection-agreement", base)

        self.request(inspect)
        self.reply()
        self.grant, body = self.projection.issue(self.inputs)
        for offset in range(0, len(body), 262144):
            part = None

            def project(raw):
                nonlocal part
                part = _part_reply(body, offset, raw)

            self.request(project)
            self.reply(part)
            self.parts += 1

        self.consume()
        while self.at < len(self.plan):
            entry = self.plan[self.at]
            if entry.kind == 5:
                self.current(entry)
            elif entry.kind == 6:
                self.observe(entry)
            elif entry.kind == 8:
                self.containment_permission()
            elif entry.kind == 9:
                self.request(self.final)
                self.reply(result=_outcome(COMPLETE))
            else:
                raise ReaderError("unhandled case 1 request")
        self.finish()


def _require_locked(fd):
    with ExitStack() as stack:
        probe = os.open(b".", oracle.OPEN_DIR, dir_fd=fd)
        stack.callback(os.close, probe)
        need(files.identity(os.fstat(probe)) == files.identity(os.fstat(fd)), "lease probe identity")
        try:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        raise ReaderError("required private lease is missing")


def _root_snapshot(evidence, label, inputs):
    base, parent = inputs.baseline, inputs.parent
    try:
        _require_locked(inputs.descriptors[1])
        _require_locked(inputs.descriptors[2])
    except (ReaderError, OSError):
        evidence["locksHeld"] = False
        raise
    failures = []
    parent_matched = False
    try:
        oracle._current_root(parent.anchor, base._metadata)
        parent_leaves = tuple(os.fsdecode(leaf) for leaf in files.names(parent.anchor.fd, 32))
        evidence["actual"]["remaining"] = list(parent_leaves)
        evidence["actual"]["fenced"] = [leaf for leaf in parent_leaves if leaf != "sentinel"]
        oracle.check_contained(base, parent)
        _parent_nodes(evidence, label, parent)
        parent_matched = True
    except (Exception, KeyboardInterrupt) as exc:
        failures.append(exc)
    try:
        base.recheck(deep=True)
        need(_observe_source(base) == base.bundle, "independent post-child source observation")
        base.recheck(deep=True)
        _check_build_cut(inputs.build_cut, base)
        _original_nodes(evidence, label, base)
        _original_members(evidence, label, base)
    except (Exception, KeyboardInterrupt) as exc:
        failures.append(exc)
    for exc in failures:
        _append_failure(evidence, exc, label)
    return not failures, parent_matched


def _append_failure(evidence, exc, cut=None):
    if isinstance(exc, ReaderError):
        reason = str(exc)[:256]
    elif isinstance(exc, OSError):
        reason = f"OS error {exc.errno}"
    elif isinstance(exc, KeyboardInterrupt):
        reason = "cancelled"
    else:
        reason = type(exc).__name__
    if cut:
        reason = f"{cut} ({reason})"
    existing = evidence["reason"]
    evidence["reason"] = (existing + " | " + reason if existing else reason)[:2048]


def _capture_after_child(evidence, inputs):
    successful = parent_matched = True
    for label in ("post-child", "delayed"):
        try:
            if label == "delayed":
                time.sleep(DELAY_SECONDS)
            current_ok, parent_ok = _root_snapshot(evidence, label, inputs)
            successful &= current_ok
            parent_matched &= parent_ok
        except (Exception, KeyboardInterrupt) as exc:
            _append_failure(evidence, exc)
            successful = parent_matched = False
    evidence["delayedComparison"] = "matched" if successful else "failed"
    return parent_matched


def _checked_path(path):
    original = os.fspath(path)
    oracle.canonical_path(original)
    path = Path(original)
    try:
        resolved = path.resolve(strict=True)
    except RuntimeError as exc:
        raise ReaderError("canonical caller path") from exc
    need(str(path) == original and resolved == path, "canonical caller path")
    return path


def run_synthetic_case(driver: Path, base: Path, case: Case) -> CaseEvidence:
    """Run only Case 1 with an explicitly supplied built test driver."""
    attempt = _fresh(set())
    evidence = _evidence(attempt)
    if type(case) is not Case or type(case.id) is not int or case != CASE_ONE:
        evidence.update(verdict="open", reason="only synthetic direct Case 1 is implemented")
        return evidence
    try:
        need("NOKO_PACKAGING_DRY_RUN" not in os.environ, "NOKO_PACKAGING_DRY_RUN is set")
        need(sys.platform == "darwin", "Case 1 requires the Darwin metadata observer")
        driver, base = _checked_path(driver), _checked_path(base)
        md = oracle._DarwinObservation()
        base_root = _root(base)
        suffix = attempt.hex()
        fixture_leaf, logs_leaf = "private copy " + suffix, "private copy logs " + suffix
        private = base / fixture_leaf
        logs = base / logs_leaf
        for path in (private, logs / "stdout.log", logs / "stderr.log"):
            oracle.canonical_path(str(path))
        with ExitStack() as stack:
            base_fd = stack.enter_context(oracle._route(base_root, md))
            base_info = os.fstat(base_fd)
            need(stat.S_IMODE(base_info.st_mode) == 0o700 and base_info.st_uid == os.geteuid(),
                 "private run base mode or owner")
            oracle._metadata(md, base_fd)
            fd = os.open(driver, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
            stack.callback(os.close, fd)
            info = os.fstat(fd)
            need(stat.S_ISREG(info.st_mode) and info.st_mode & stat.S_IXUSR
                 and not info.st_mode & 0o7022 and info.st_uid == os.geteuid()
                 and md.path(fd) == os.fsencode(driver)
                 and files.stable(driver.lstat()) == files.stable(info), "driver identity or executable mode")
            os.mkdir(logs_leaf, 0o700, dir_fd=base_fd)
            tree = OwnedTree(base_fd)
            stack.callback(tree.cleanup)
            fixture = tree.mkdir(base_fd, fixture_leaf)
            with ExitStack() as custody:
                inputs = _prepare(custody, tree, fixture, private, md)
                projection = _projection(inputs, attempt, os.fsencode(private))
                plan = _plan(_part_count(projection.size))
                expected = _planned_events(plan)
                frozen = (MappingProxyType({**event, "result": MappingProxyType(event["result"])
                                            if event["result"] is not None else None})
                          for event in expected)
                transcript = oracle.Transcript(attempt, CASE_ONE.id, (entry.kind for entry in plan), frozen)
                evidence["expected"] = _trace(expected)
                evidence["expected"].update(last="Private_Copy", consumed=1, outcome=_outcome(COMPLETE),
                                            containment=_outcome(COMPLETE), close=_outcome(COMPLETE),
                                            laterEvidenceEmpty=True, remaining=["sentinel"])
                _require_locked(inputs.descriptors[1])
                _require_locked(inputs.descriptors[2])
                evidence.update(locksHeld=True, isolated=True)
                _original_nodes(evidence, "pre-spawn", inputs.baseline)
                _original_members(evidence, "baseline", inputs.baseline)
                _parent_nodes(evidence, "pre-spawn", inputs.parent)
                command = dict(argv=[str(driver), "-tests:private_copy_case"], exit=None,
                               stdout=str(logs / "stdout.log"), stderr=str(logs / "stderr.log"),
                               complete=False)
                evidence["commands"].append(command)
                try:
                    with _driver(driver, fd, inputs, projection.grant_deadline,
                                 command, base_fd, logs_leaf, evidence) as running:
                        session = Session(running, inputs, projection, plan, transcript, attempt, evidence)
                        try:
                            session.exchange()
                        except (Exception, KeyboardInterrupt) as exc:
                            _append_failure(evidence, exc, "driver exchange")
                            for label, error in (("first primary", session.first_primary),
                                                 ("first cleanup", session.first_cleanup)):
                                if error is not None:
                                    (code, ordinal), name = error
                                    _append_failure(evidence, ReaderError(
                                        f"{WORKER_CALLS[code]} #{ordinal} {name}"), label)
                            raise
                    need(command["complete"] and command["exit"] == 0, "complete driver command evidence")
                except (Exception, KeyboardInterrupt) as exc:
                    if not evidence["reason"]:
                        _append_failure(evidence, exc, "driver")
                finally:
                    if not _capture_after_child(evidence, inputs):
                        tree.fence(inputs.descriptors[1])
        if not evidence["reason"]:
            need(evidence["actual"] == evidence["expected"] and evidence["locksHeld"]
                 and evidence["isolated"] and evidence["delayedComparison"] == "matched",
                 "incomplete Case 1 evidence")
            evidence.update(verdict="matched", reason="Case 1 transcript and custody matched")
    except (Exception, KeyboardInterrupt) as exc:
        _append_failure(evidence, exc)
    return evidence
