"""Independent byte oracle for synthetic desktop image handoff sets.

The caller supplies approvals and fresh observations from outside the set.
Authentication, filesystem custody, and obtaining native observations belong
to the caller. This module operates entirely on in-memory fixture bytes.
"""

from dataclasses import dataclass
from hashlib import sha256
import re
from struct import pack
from typing import Mapping


RECORD_LIMIT = 256 * 1024
VERSION_LIMIT = 128
ASSET_LIMIT = len(b"noko-app-") + VERSION_LIMIT + len(b"-darwin-arm64.dmg")
MEASUREMENT_LIMIT = (1 << 63) - 1
FORMAT = b"noko.desktop.image.v1"
INVENTORY_DOMAIN = b"noko.desktop.image.inventory.v1"
PLIST = b"Contents/Info.plist"
ICON = b"Contents/Resources/NokoAppIcon.icns"
TICKET = b"Contents/CodeResources"
CODE_PATHS = (b"Contents/MacOS/noko-storage", b"Contents/MacOS/noko", b"Contents/MacOS/noko-app")
BUNDLE_ID = b"com.tacogips.noko.app"
URL_ROOT = b"https://github.com/tacogips/noko/releases/download/"
CASK_PATH = b"Casks/noko-app.rb"
BINARY_PATH = b"Noko.app/Contents/MacOS/noko"

# Byte order, with kind, role and mode fixed by the wire contract.
APP_LAYOUT = (
    (b"", 1, 0, 0o755),
    (b"Contents", 1, 0, 0o755),
    (TICKET, 6, 0, 0o644),
    (PLIST, 3, 0, 0o644),
    (b"Contents/MacOS", 1, 0, 0o755),
    (CODE_PATHS[1], 2, 1, 0o755),
    (CODE_PATHS[2], 2, 0, 0o755),
    (CODE_PATHS[0], 2, 2, 0o755),
    (b"Contents/Resources", 1, 0, 0o755),
    (ICON, 4, 0, 0o644),
    (b"Contents/_CodeSignature", 1, 0, 0o755),
    (b"Contents/_CodeSignature/CodeResources", 5, 0, 0o644),
)
FILE_LIMITS = {2: 512 * 1024 * 1024, 3: RECORD_LIMIT, 4: 16 * 1024 * 1024,
               5: RECORD_LIMIT, 6: RECORD_LIMIT}


class RecordError(ValueError):
    """The supplied set or independent evidence violates the fixture contract."""


def require(condition, field):
    if not condition:
        raise RecordError(field)


def digest(raw):
    return sha256(raw).digest()


@dataclass(frozen=True)
class Measurement:
    length: int
    digest: bytes


@dataclass(frozen=True)
class Request:
    request: bytes
    attempt: bytes
    build_generation: bytes
    build_digest: bytes
    bundle_generation: bytes
    bundle_digest: bytes
    stage_tree: bytes
    policy: bytes
    revision: bytes
    version: bytes
    build_number: int


@dataclass(frozen=True)
class Policy:
    signer: bytes
    team: bytes
    leaf: bytes
    identifiers: tuple[bytes, ...]
    entitlements: tuple[bytes, ...]
    ticket_attribute: tuple[bytes, bytes] | None = None


@dataclass(frozen=True)
class Submission:
    id: bytes
    input: Measurement


@dataclass(frozen=True)
class Destination:
    device: int
    inode: int
    leaf: bytes


@dataclass(frozen=True)
class Approval:
    request: Request
    policy: Policy
    app_submission: Submission
    image_submission: Submission
    manifest: bytes
    cask: bytes
    image: Measurement
    destination: Destination


@dataclass(frozen=True)
class App:
    # Root uses the empty path; directories have None for content.
    nodes: Mapping[bytes, tuple[int, bytes | None]]
    attributes: Mapping[tuple[bytes, bytes], bytes]


@dataclass(frozen=True)
class Observations:
    original_plist: bytes
    original_icon: bytes
    app_zip: bytes
    signed_dmg: bytes
    frozen_app: App
    mounted_app: App
    destination: Destination
    image_hardened: bool


@dataclass(frozen=True)
class VerifiedRecords:
    asset: bytes
    image: Measurement
    url: bytes
    binary: bytes


def measurement(raw, bound, field):
    require(type(raw) is bytes and 0 < len(raw) <= bound, field + " size")
    return Measurement(len(raw), digest(raw))


def nonzero(raw, length):
    return type(raw) is bytes and len(raw) == length and any(raw)


def valid_version(version):
    if not 0 < len(version) <= VERSION_LIMIT:
        return False
    base, plus, build = version.partition(b"+")
    core, dash, pre = base.partition(b"-")
    if not re.fullmatch(rb"(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){2}", core):
        return False
    for exists, tail in ((dash, pre), (plus, build)):
        if exists and not re.fullmatch(rb"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*", tail):
            return False
    return not any(len(part) > 1 and part.startswith(b"0") and part.isdigit()
                   for part in pre.split(b"."))


def token(value, bound):
    return (0 < len(value) <= bound and re.fullmatch(rb"[a-zA-Z0-9][a-zA-Z0-9._-]*", value)
            and not value.endswith(b"."))


def valid_destination(destination):
    leaf = destination.leaf
    return (0 < destination.device < 1 << 64 and 0 < destination.inode < 1 << 64
            and 0 < len(leaf) <= 255 and leaf not in (b".", b"..")
            and b"/" not in leaf and b"\0" not in leaf)


class Cursor:
    def __init__(self, raw):
        require(type(raw) is bytes and 0 < len(raw) <= RECORD_LIMIT, "manifest size")
        self.raw = raw
        self.at = 0

    def take(self, size, field):
        end = self.at + size
        require(end <= len(self.raw), "truncated " + field)
        value = self.raw[self.at:end]
        self.at = end
        return value

    def number(self, width, expected, field):
        require(int.from_bytes(self.take(width, field), "big") == expected, field)

    def fixed(self, expected, field):
        require(self.take(len(expected), field) == expected, field)

    def text(self, bound, expected, field):
        size = int.from_bytes(self.take(4, field + " length"), "big")
        require(size <= bound, field + " bound")
        require(self.take(size, field) == expected, field)

    def measured(self, expected, field):
        self.number(8, expected.length, field + " length")
        self.fixed(expected.digest, field + " digest")

    def finish(self):
        require(self.at == len(self.raw), "trailing manifest bytes")


def inventory(app, attribute, observations):
    layout = tuple(row for row in APP_LAYOUT if attribute is None or row[0] != TICKET)
    require(len(app.nodes) == len(layout) and all(row[0] in app.nodes for row in layout),
            "app inventory paths")
    require(len(app.attributes) == int(attribute is not None), "app ticket attributes")
    members = []
    for path, kind, role, mode in layout:
        actual_mode, content = app.nodes[path]
        require(actual_mode == mode, "app inventory mode")
        if kind == 1:
            require(content is None, "app directory")
            measure = Measurement(0, bytes(32))
        else:
            measure = measurement(content, FILE_LIMITS[kind], "app inventory file")
        members.append((path, kind, role, mode, measure))
    require(app.nodes[PLIST][1] == observations.original_plist, "original plist")
    require(app.nodes[ICON][1] == observations.original_icon, "original icon")
    if attribute is None:
        return tuple(members), None
    require(attribute in app.attributes, "app ticket attribute slot")
    return tuple(members), measurement(app.attributes[attribute], RECORD_LIMIT, "app ticket attribute")


def app_subject(members, attribute, attribute_measure):
    """Hash the fresh frozen inventory under its own wire domain."""
    def text(value):
        return pack(">I", len(value)) + value

    parts = [text(INVENTORY_DOMAIN), pack(">BI", 1 if attribute is None else 2, len(members))]
    for path, kind, role, mode, measure in members:
        parts.extend((text(path), pack(">BBHQ", kind, role, mode, measure.length), measure.digest))
    if attribute is not None:
        path, name = attribute
        parts.extend((text(path), text(name), pack(">Q", attribute_measure.length), attribute_measure.digest))
    return digest(b"".join(parts))


def read_request(cursor, request):
    cursor.text(len(FORMAT), FORMAT, "format")
    cursor.number(1, 2, "fixture namespace")
    for name, size in (("request", 32), ("attempt", 16), ("build_generation", 16),
                       ("build_digest", 32), ("bundle_generation", 16), ("bundle_digest", 32),
                       ("stage_tree", 32), ("policy", 32)):
        field = name.replace("_", " ")
        value = getattr(request, name)
        require(nonzero(value, size), "approved " + field)
        cursor.fixed(value, field)
    require(re.fullmatch(rb"[0-9a-f]{40}", request.revision) and request.revision != b"0" * 40,
            "approved revision")
    require(0 < request.build_number < 1 << 64, "approved build number")
    cursor.text(40, request.revision, "revision")
    cursor.text(VERSION_LIMIT, request.version, "version")
    cursor.text(12, b"darwin-arm64", "target")
    cursor.number(8, request.build_number, "build number")
    cursor.number(1, 1, "embedded image ticket layout")


def read_inventory(cursor, attribute, members, attribute_measure):
    cursor.number(1, 1 if attribute is None else 2, "app ticket layout")
    cursor.number(4, len(members), "inventory count")
    for path, kind, role, mode, measure in members:
        cursor.text(255, path, "inventory path")
        cursor.number(1, kind, "inventory kind")
        cursor.number(1, role, "inventory role")
        cursor.number(2, mode, "inventory mode")
        cursor.measured(measure, "inventory")
    if attribute is not None:
        cursor.text(255, attribute[0], "ticket attribute path")
        cursor.text(127, attribute[1], "ticket attribute name")
        cursor.measured(attribute_measure, "ticket attribute")


def read_submission(cursor, request, approval, kind, field):
    cursor.fixed(request.request, field + " request")
    cursor.fixed(request.attempt, field + " attempt")
    cursor.fixed(approval.id, field + " ID")
    cursor.number(1, kind, field + " kind")
    cursor.measured(approval.input, field + " input")
    cursor.number(1, 1, field + " Accepted")


def read_signatures(cursor, policy, subjects, image_hardened):
    require(re.fullmatch(rb"[ -~]{1,256}", policy.signer) and policy.signer.strip() == policy.signer,
            "approved signer")
    require(re.fullmatch(rb"[A-Z0-9]{10}", policy.team), "approved team")
    require(nonzero(policy.leaf, 32), "approved leaf certificate")
    require(len(policy.identifiers) == len(policy.entitlements) == 5, "approved signature count")
    storage, cli, main, outer, _ = policy.identifiers
    require(main == outer == BUNDLE_ID and len({storage, cli, main}) == 3, "approved identifiers")
    for target, (identifier, entitlements, subject) in enumerate(zip(
            policy.identifiers, policy.entitlements, subjects, strict=True)):
        require(token(identifier, 128), "approved identifier")
        require(nonzero(entitlements, 32), "approved entitlement digest")
        cursor.number(1, target, "signature target")
        cursor.text(256, policy.signer, "signature signer")
        cursor.text(10, policy.team, "signature team")
        cursor.text(128, identifier, "signature identifier")
        cursor.fixed(policy.leaf, "signature leaf certificate")
        cursor.fixed(entitlements, "signature entitlement digest")
        cursor.fixed(subject, "signature subject")
        cursor.number(1, 1, "signature Developer ID trust")
        cursor.number(1, 1, "signature empty effective entitlements")
        cursor.number(1, 1, "signature timestamp")
        cursor.number(1, 1 if target < 4 else int(image_hardened), "signature hardened")


def expected_cask(version, image_hex):
    return (
        b'cask "noko-app" do\n  version "' + version + b'"\n  sha256 "' + image_hex + b'"\n'
        b'  arch arm: "arm64"\n'
        b'  url "https://github.com/tacogips/noko/releases/download/v#{version}/'
        b'noko-app-#{version}-darwin-#{arch}.dmg"\n'
        b'  name "Noko"\n'
        b'  desc "Native macOS desktop application for Noko"\n'
        b'  depends_on arch: :arm64\n'
        b'  depends_on macos: :sonoma\n'
        b'  app "Noko.app"\n'
        b'  binary "#{appdir}/Noko.app/Contents/MacOS/noko"\n'
        b'  caveats <<~EOS\n'
        b'    An existing noko command at the Homebrew link destination is a conflict.\n'
        b'    For the command-line tool alone, use brew install tacogips/tap/noko.\n'
        b'  EOS\nend\n'
    )


def verify_final_records(files: Mapping[bytes, bytes], approved: Approval,
                         observed: Observations) -> VerifiedRecords:
    """Check a complete fixture handoff set with distinct approval and observations."""
    require(isinstance(approved, Approval), "independent approval required")
    require(valid_destination(observed.destination) and observed.destination == approved.destination,
            "approved destination")
    request, policy = approved.request, approved.policy
    version = request.version
    require(valid_version(version), "approved version")
    asset = b"noko-app-" + version + b"-darwin-arm64.dmg"
    checksum_name = asset + b".sha256"
    require(len(files) == 4 and all(name in files for name in
            (asset, checksum_name, b"image.record", CASK_PATH)), "handoff file set")

    image = measurement(files[asset], MEASUREMENT_LIMIT, "final image")
    require(image == approved.image, "approved final image")
    app, disk = approved.app_submission, approved.image_submission
    require(nonzero(app.id, 16) and nonzero(disk.id, 16) and app.id != disk.id, "distinct submission IDs")
    require(measurement(observed.app_zip, MEASUREMENT_LIMIT, "app ZIP") == app.input, "retained app ZIP")
    require(measurement(observed.signed_dmg, MEASUREMENT_LIMIT, "signed DMG") == disk.input,
            "retained signed DMG")
    require(len({app.input.digest, disk.input.digest, image.digest}) == 3, "distinct submission and final digests")

    attribute = policy.ticket_attribute
    if attribute is not None:
        require(attribute[0] in {row[0] for row in APP_LAYOUT if row[0] != TICKET}
                and token(attribute[1], 127), "approved ticket attribute")
    members, attr_measure = inventory(observed.frozen_app, attribute, observed)
    require(inventory(observed.mounted_app, attribute, observed) == (members, attr_measure),
            "mounted app differs from frozen app")
    subject = app_subject(members, attribute, attr_measure)
    code_digests = {path: measure.digest for path, _, _, _, measure in members}

    cursor = Cursor(files[b"image.record"])
    require(nonzero(approved.manifest, 32) and digest(cursor.raw) == approved.manifest, "approved manifest pin")
    read_request(cursor, request)
    read_inventory(cursor, attribute, members, attr_measure)
    read_submission(cursor, request, app, 1, "app submission")
    read_submission(cursor, request, disk, 2, "image submission")
    require(type(observed.image_hardened) is bool, "observed image hardened")
    subjects = tuple(code_digests[path] for path in CODE_PATHS) + (subject, image.digest)
    read_signatures(cursor, policy, subjects, observed.image_hardened)
    for name, submission, expected in (("app", app, subject), ("image", disk, image.digest)):
        cursor.fixed(submission.id, name + " ticket submission")
        cursor.fixed(expected, name + " ticket subject")
        cursor.number(1, 1, name + " ticket validation")
    for name, kind, expected in (("app", 1, subject), ("image", 2, image.digest)):
        cursor.number(1, kind, name + " assessment kind")
        cursor.fixed(expected, name + " assessment subject")
        cursor.number(1, 1, name + " assessment verdict")

    image_hex = image.digest.hex().encode("ascii")
    checksum = image_hex + b"  " + asset + b"\n"
    cursor.text(ASSET_LIMIT, asset, "asset")
    cursor.measured(image, "final image")
    cursor.fixed(digest(checksum), "sidecar digest")
    cursor.finish()
    require(type(files[checksum_name]) is bytes and files[checksum_name] == checksum, "exact checksum bytes")
    cask = files[CASK_PATH]
    require(type(cask) is bytes and cask == expected_cask(version, image_hex), "exact cask bytes")
    require(nonzero(approved.cask, 32) and digest(cask) == approved.cask, "approved cask pin")
    return VerifiedRecords(asset, image, URL_ROOT + b"v" + version + b"/" + asset, BINARY_PATH)
