"""Independent oracle for the five-ordinal synthetic X attachment journal."""

from dataclasses import dataclass
from hashlib import sha256
import os
import stat
import struct

CHUNK = 4194304
TOTAL = CHUNK + 97
ISSUER = "https://api.x.com"
HOST = "api.x.com"
WRITER = (
    (18, "create_post"), (54, "finalize_media_upload"), (72, "upload_media"),
    (73, "append_media_upload"), (77, "media.initialize"),
)
READER = ((78, "media.status"),)
# The command envelope and the sealed recipe have different explicit orders.
GRANTS = ("upload_media", "media.initialize", "append_media_upload", "finalize_media_upload")
RELATED = ("media.initialize", "upload_media", "append_media_upload", "finalize_media_upload",
           "media.status")
REQUEST_LIMIT = 512 * 1024 * 1024
NS = 1_000_000_000
ZERO = bytes(32)
EMPTY_ID = bytes(16)
COMPLETE, PENDING = 5, 4
KINDS = {"Preview": 1, "Consumed": 2, "Action": 3, "Claim": 4, "Receipt": 5,
         "Resolution": 6, "Processing_Poll": 8}
RECORD = struct.Struct("<8sBBH16s16s" + "32s" * 10 + "qqqIIQBH512s32s")
INIT_BODY = b'{"media_type":"image/png","total_bytes":4194401,"media_category":"tweet_image"}'
PUBLISH_BODY = b'{"text":"hello","media":{"media_ids":["123"]}}'


def digest(*fields):
    fingerprint = sha256()
    for field in fields:
        if isinstance(field, int):
            field = struct.pack("<Q", field)
        elif isinstance(field, str):
            field = field.encode()
        fingerprint.update(struct.pack("<Q", len(field)))
        fingerprint.update(field)
    return fingerprint.digest()


def policy_generation(alias, profile, tier, scopes, rights, roots, observation):
    login, generation = observation.split()
    assert len(bytes.fromhex(login)) == 16 and bytes.fromhex(login) != EMPTY_ID
    assert generation == "1"
    fields = [profile, 1, 1, alias, "local", ISSUER, "9", "fixture", scopes,
              REQUEST_LIMIT, 1024**3, REQUEST_LIMIT, 5005, 86400, len(rights)]
    for number, name in sorted(rights, key=lambda right: right[1]):
        fields.extend((number, name))
    fields.extend((2, "", "123", len(roots), *roots))
    encoded = "noko-social-policy:1:" + "".join(
        f"{len(str(field).encode())}:{field}" for field in fields
    )
    return digest("noko.x.policy.v1", 1, tier, encoded, bytes.fromhex(login), 1, 0)


def right_digest(name, alias):
    return digest("noko.x.rights.v1", name, alias, "", "")


def wire_digest(target, body=b"", content="", correlation="", region=None, *, credential=True):
    fields = ["noko.social.wire.v1", 3, HOST, target, 0, correlation, int(bool(content))]
    if content:
        fields.extend(("Content-Type", content))
    fields.append(int(credential))
    if credential:
        fields.extend(("Authorization", "Bearer "))
    fields.extend((0, 0, 0, 1024**2, 64 * 1024, 10 * NS, 30 * NS, 30 * NS, 120 * NS))
    fields.extend((0, body) if region is None else (1, *region))
    return digest(*fields)


def append_envelope(boundary, segment):
    prefix = (f'--{boundary}\r\nContent-Disposition: form-data; name="segment_index"\r\n\r\n'
              f'{segment}\r\n--{boundary}\r\nContent-Disposition: form-data; name="media"; '
              'filename="media"\r\nContent-Type: image/png\r\n\r\n')
    return prefix.encode(), f"\r\n--{boundary}--\r\n".encode()


@dataclass(frozen=True)
class Recipe:
    owner: bytes
    rights: bytes
    generation: bytes
    resource: bytes
    action: bytes
    plan: bytes
    wires: tuple
    init_wire: bytes
    boundary: str

    @classmethod
    def fixture(cls, path, data, correlation, observations, root):
        assert len(data) == TOTAL
        writer_login, reader_login = observations
        root_path = str(path.parent)
        writer_generation = policy_generation(
            "xw", 24, "x:writer",
            "bookmark.write dm.write follows.write like.write list.write mute.write tweet.read tweet.write users.read",
            WRITER, ("", root_path), writer_login,
        )
        reader_generation = policy_generation(
            "xr", 23, "x:reader", "tweet.read users.read", READER, ("",), reader_login,
        )
        owner = digest("noko.x.owner.v1", ISSUER, "9", "fixture", "xw", 24)
        reader_owner = digest("noko.x.owner.v1", ISSUER, "9", "fixture", "xr", 23)
        rights = digest("noko.x.invocation-rights.v1", right_digest("create_post", "xw"), str(path), "",
                        *(part for grant in (*GRANTS, "media.status")
                          for part in (grant, "xr" if grant == "media.status" else "xw")))
        generation = digest("noko.x.invocation-policies.v1", writer_generation, writer_generation,
                            root.st_dev, root.st_ino, *((root_path, writer_generation) * 4),
                            "", reader_generation)
        resource = digest("noko.x.media.resource.v1", 18, "", "", "", "")
        action = digest("noko.x.media.action.v1", resource, correlation,
                        *(() if correlation else ("hello", str(path))))

        info = path.stat()
        times = (*divmod(info.st_mtime_ns, NS), *divmod(info.st_ctime_ns, NS))
        identity = digest("noko.social.file.v1", info.st_dev, info.st_ino, TOTAL, *times)
        contents = sha256(data).digest()
        boundary = "noko-" + digest("noko.x.media.boundary.v1", contents, str(path), 0).hex()
        init_wire = wire_digest("/2/media/upload/initialize", INIT_BODY, "application/json")
        appends = []
        for segment, offset, length in ((0, 0, CHUNK), (1, CHUNK, 97)):
            prefix, suffix = append_envelope(boundary, segment)
            appends.append(wire_digest(
                "/2/media/upload/123/append", content="multipart/form-data; boundary=" + boundary,
                correlation="123", region=(identity, contents, TOTAL, offset, length, prefix, suffix),
            ))
        wires = (init_wire, *appends, wire_digest("/2/media/upload/123/finalize", correlation="123"),
                 wire_digest("/2/tweets", PUBLISH_BODY, "application/json"))

        bindings = []
        for number, name in ((77, RELATED[0]), (72, RELATED[1]), (73, RELATED[2]),
                             (54, RELATED[3]), (78, RELATED[4])):
            reader = number == 78
            bindings.extend((number, reader_owner if reader else owner,
                             right_digest(name, "xr" if reader else "xw"), generation,
                             0 if reader else REQUEST_LIMIT))
        operands = digest("noko.x.media.operands.v1", 18, HOST, "Bearer ", "9", 30000, correlation,
                          1, "id", 1, '"hello"', 0, str(path), "image/png", "tweet_image", "",
                          boundary, TOTAL, contents, identity, *bindings,
                          wire_digest("/", credential=False))
        recipes = []
        # Kind, right, INIT ordinal, segment, region, bytes before/after, request cap.
        for ordinal, (kind, right, init, segment, offset, length, before, after, cap) in enumerate((
            (2, 77, 1, 0, 0, 0, 0, 0, REQUEST_LIMIT),
            (3, 73, 1, 0, 0, CHUNK, 0, CHUNK, REQUEST_LIMIT),
            (3, 73, 1, 1, CHUNK, 97, CHUNK, TOTAL, REQUEST_LIMIT),
            (4, 54, 1, 0, 0, 0, TOTAL, TOTAL, REQUEST_LIMIT),
            (6, 18, 0, 0, 0, 0, TOTAL, TOTAL, 262144),
        ), 1):
            reply = digest("noko.x.media.reply.v1", kind, ordinal, after)
            wire = init_wire if ordinal == 1 else digest(
                "noko.x.media.recipe.v1", operands, kind, ordinal, right, HOST, 0, init, segment,
                offset, length, before, after, cap, *((10, 5) if ordinal == 4 else ()),
            )
            recipes.extend((ordinal, 1 if ordinal == 1 else 2, 0, wire, reply))
        plan = digest("noko.social.plan.x-files.v1", 1, 18, owner, rights, generation, resource,
                      action, operands, ZERO, EMPTY_ID, 5, *recipes, 1, str(path), path.name,
                      TOTAL, contents, identity, 1, 4, reader_owner, right_digest("media.status", "xr"),
                      generation, HOST, 10, NS, 5 * NS)
        return cls(owner, rights, generation, resource, action, plan, wires, init_wire, boundary)

    def action_leaf(self):
        identity = digest("noko.social.action.v1", 1, self.owner, self.resource, self.action)
        return "social-action-v1-" + identity.hex() + EMPTY_ID.hex()

    def lock_leaf(self):
        return "social-lock-v1-" + digest("noko.social.resource.v1", 1, self.owner, self.resource).hex()


@dataclass(frozen=True)
class Record:
    magic: bytes
    kind: int
    family: int
    operation: int
    intent: bytes
    previous: bytes
    owner: bytes
    rights: bytes
    generation: bytes
    resource: bytes
    action: bytes
    plan: bytes
    launch: bytes
    parent: bytes
    wire: bytes
    evidence: bytes
    issued: int
    expires: int
    tick: int
    phases: int
    ordinal: int
    acknowledged: int
    category: int
    correlation_size: int
    correlation: bytes
    tag: bytes


def observations(lines):
    rows, progress = {}, None
    for line in lines:
        kind, *fields = line.split()
        if kind == "Resolution_Progress":
            assert progress is None
            progress = tuple(fields)
            continue
        ordinal, attempt, state, *payload = fields
        coordinate = kind, int(ordinal), int(attempt)
        assert kind in KINDS and coordinate not in rows
        assert state in ("Verified", "Missing", "Invalid")
        if state == "Verified":
            encoded, = payload
            row = Record(*RECORD.unpack(bytes.fromhex(encoded)))
            assert row.kind == KINDS[kind]
            rows[coordinate] = row
        else:
            assert not payload
            rows[coordinate] = state
    expected = {(kind, 0, 0) for kind in ("Preview", "Consumed", "Action")}
    expected.update((kind, phase, 0) for phase in range(1, 6)
                    for kind in ("Claim", "Receipt", "Resolution"))
    expected.update(("Processing_Poll", 4, attempt) for attempt in range(1, 11))
    assert rows.keys() == expected
    return rows, progress


def inspect(j, fd, intent):
    directory = os.fstat(fd)
    return observations(j.invoke("inspect-attached-journal", intent, str(directory.st_dev), str(directory.st_ino)))


def leaf(intent, kind, ordinal=0):
    return f"social-v1-{intent}-{kind}" + (f"{ordinal:08x}" if ordinal else "")


def journal_leaves(fd):
    return {name for name in os.listdir(fd)
            if name.startswith(("social-", "x-time-", ".noko-x-media-recovery-", "x-journal"))}


def check_journal(fd, observed, recipe, approval, replies=(), *, resolution=None, polls=0):
    rows, intermediate = observed
    intent = approval["intent"]
    names = {leaf(intent, 1), "x-journal-key", f"x-time-{intent}", f".noko-x-media-recovery-{intent}"}
    preview = rows["Preview", 0, 0]
    assert isinstance(preview, Record) and preview.tick > 0
    assert preview.tag.hex() == approval["confirm"]
    tags = set()

    def require(kind, ordinal=0, *, attempt=0, parent=ZERO, wire=ZERO, correlation=b"",
                category=0, evidence=ZERO, acknowledged=0):
        row = rows[kind, ordinal, attempt]
        assert isinstance(row, Record), (kind, ordinal, attempt, row)
        expected = Record(b"NOKOSOC\x02", KINDS[kind], 1, 18, bytes.fromhex(intent), EMPTY_ID,
                          recipe.owner, recipe.rights, recipe.generation, recipe.resource, recipe.action,
                          recipe.plan, ZERO, parent, wire, evidence, approval["issued"], approval["expires"],
                          preview.tick, 5, ordinal, acknowledged, category, len(correlation),
                          correlation.ljust(512, b"\0"), row.tag)
        assert row == expected and row.tag != ZERO, (kind, ordinal, attempt, "record payload mismatch")
        assert row.tag not in tags, (kind, ordinal, attempt, "duplicate authenticated tag")
        tags.add(row.tag)
        return row.tag

    require("Preview")
    consumed = bool(replies)
    if consumed:
        names.update((leaf(intent, 2), leaf(intent, 7), recipe.action_leaf(), recipe.lock_leaf()))
        parent = require("Consumed", parent=preview.tag)
        require("Action", parent=parent)
    else:
        assert rows["Consumed", 0, 0] == rows["Action", 0, 0] == "Missing"

    for ordinal, wire in enumerate(recipe.wires, 1):
        if ordinal > len(replies):
            assert rows["Claim", ordinal, 0] == rows["Receipt", ordinal, 0] == "Missing"
        else:
            names.update((leaf(intent, 4, ordinal), leaf(intent, 5, ordinal)))
            claim_correlation = b"" if ordinal in (1, 5) else b"123"
            claim = require("Claim", ordinal, parent=parent, wire=wire, correlation=claim_correlation)
            category, reply = replies[ordinal - 1]
            acknowledged = (0, CHUNK, TOTAL, TOTAL, TOTAL)[ordinal - 1]
            receipt = require("Receipt", ordinal, parent=claim, wire=wire,
                              correlation=b"81" if ordinal == 5 else b"123",
                              category=category, evidence=sha256(reply).digest(), acknowledged=acknowledged)
            parent = receipt
        if ordinal != 4 or resolution is None:
            assert rows["Resolution", ordinal, 0] == "Missing", ("resolution", ordinal)
        else:
            assert replies[3][0] == PENDING
            names.add(leaf(intent, 6, 4))
            parent = require("Resolution", 4, parent=receipt, wire=wire, correlation=b"123",
                             category=COMPLETE, evidence=sha256(resolution).digest(), acknowledged=TOTAL)
            assert intermediate == ("Complete", "4", "4", str(TOTAL), "true")
        if ordinal == 4:
            for attempt in range(1, 11):
                if attempt <= polls:
                    assert replies[3][0] == PENDING
                    names.add(leaf(intent, 8, 4) + f"-{attempt - 1}")
                    require("Processing_Poll", 4, attempt=attempt, parent=receipt, wire=wire,
                            correlation=b"123", category=PENDING, acknowledged=TOTAL,
                            evidence=digest("noko.social.x.processing-poll.v2", receipt, attempt))
                else:
                    assert rows["Processing_Poll", 4, attempt] == "Missing"
    if resolution is None:
        assert intermediate is None

    # Ignore fixture inputs and the credential subdirectory. All journal and
    # recovery leaves in this single-intent directory must be accounted for.
    actual = journal_leaves(fd)
    assert actual == names, (sorted(actual - names), sorted(names - actual))
    if consumed:
        for name in (leaf(intent, 7), recipe.lock_leaf()):
            info = os.stat(name, dir_fd=fd, follow_symlinks=False)
            assert (info.st_mode, info.st_uid, info.st_nlink, info.st_size) == (
                stat.S_IFREG | 0o600, os.geteuid(), 1, 0,
            )
