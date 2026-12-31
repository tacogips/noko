"""Bind the native inspector's authenticated projections to the fixture and filesystem."""
from dataclasses import dataclass
import ctypes
import errno
import hashlib
import hmac
import json
import os
import re
import stat
import struct

from race_harness_io import OPEN_FLAGS, RaceFiles, RaceError, private_directory, require
from race_oracle_files import Entry, Metadata, Record

RECORDS = ("Preview", "Consumed", "Action", "Claim", "Receipt", "Resolution")
KINDS = {name: kind for kind, name in enumerate(RECORDS, 1)}
RECORD_BYTES = 951
# Packed v1 Record through correlation[512], excluding its final 32-byte tag.
RECORD_PREFIX = struct.Struct("<8sBBH16s16s" + "32s" * 10 + "qqqIIQBH512s")
PREVIEW_GENERATION = slice(108, 140)
PREVIEW_TICK_OFFSET = 380
JOURNAL_KEY = "x-journal-key"
PARENTS = {"Consumed": "Preview", "Action": "Consumed", "Claim": "Consumed", "Receipt": "Claim"}
PARTIAL_KINDS = ("Consumed", "Action", "Claim", "Receipt")
MAX_FILE = 32768
EXTRA = {"Clock": "clock", "Submission": "submission", "Resource": "resource",
         "Resolution": "resolution", "Consumed": "fault_consumed"}


def unique_json(raw):
    def unique(pairs):
        value = dict(pairs)
        require(len(value) == len(pairs), "duplicate JSON member")
        return value

    def invalid_constant(_):
        raise RaceError("invalid JSON constant")

    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=invalid_constant)


def digest(value, context="confirmation"):
    require(type(value) is str and re.fullmatch("[0-9a-f]{64}", value), f"invalid digest at {context}")
    return bytes.fromhex(value)


def commit(nonce, domain, value):
    return hmac.digest(nonce, bytes((domain,)) + value, "sha256")


def framed(*fields):
    output = hashlib.sha256()
    for field in fields:
        value = struct.pack("<Q", field) if type(field) is int else field
        output.update(struct.pack("<Q", len(value)))
        output.update(value)
    return output.digest()


class Recipe:
    """Fixed standalone create_post inputs, independent of native observations."""
    def __init__(self, case, intent, confirm, issued, nonce):
        require((case.id, case.name, case.method, case.path, case.arguments, case.body, case.selected, case.provider)
                == (18, "create_post", "POST", "/2/tweets", {"text": "Hi"}, {"text": "Hi"}, {"id": "81"},
                    {"data": {"id": "81", "text": "Hi"}}), "unexpected reviewed race vector")
        self.intent = bytes.fromhex(intent)
        self.confirm = digest(confirm)
        require(len(self.intent) == 16 and any(self.intent) and any(self.confirm), "invalid approval input")
        self.nonce, self.issued = nonce, issued
        self.expires = issued + 300
        self.owner = framed(b"noko.x.owner.v1", b"https://api.x.com", b"9", b"fixture", b"xw", 24)
        self.rights = framed(b"noko.x.rights.v1", b"create_post", b"xw", b"", b"")
        self.resource = framed(b"noko.x.resource.v1", b"", 18)
        self.action = framed(b"noko.x.action.v1", self.resource, b"concurrent")
        self.body = b'{"text":"Hi"}'
        self.response = json.dumps(case.provider).encode()
        second = 1_000_000_000
        self.wire = framed(b"noko.social.wire.v1", 3, b"api.x.com", b"/2/tweets", 0, b"",
                           1, b"Content-Type", b"application/json", 1, b"Authorization", b"Bearer ",
                           0, 0, 0, 16 * 1024 * 1024, 64 * 1024,
                           10 * second, 30 * second, 30 * second, 120 * second, 0, self.body)
        base = "social-v1-" + intent + "-"
        self.names = {name: base + str(kind) + ("00000001" if kind >= 4 else "")
                      for name, kind in KINDS.items()}
        self.names.update(Clock="x-time-" + intent, Submission=base + "7",
                          Resource="social-lock-v1-" + framed(
                              b"noko.social.resource.v1", 1, self.owner, self.resource).hex(),
                          Action="social-action-v1-" + framed(
                              b"noko.social.action.v1", 1, self.owner, self.resource, self.action).hex()
                          + "0" * 32)
        self.leaves = {name: self.commit(1, filename.encode()) for name, filename in self.names.items()}

    def commit(self, domain, value):
        return commit(self.nonce, domain, value)

    def plan(self, generation):
        operands = framed(b"noko.x.operands.v1", self.wire, 30000, b"id")
        reply = framed(b"noko.x.reply.v1", 18)
        return framed(b"noko.social.plan.v1", 1, 18, self.owner, self.rights, generation,
                      self.resource, self.action, operands, bytes(32), bytes(16),
                      1, 1, 1, 0, self.wire, reply, 0)


@dataclass(frozen=True)
class Item:
    entry: Entry
    change: tuple


def metadata(info, acl=False):
    return Metadata(info.st_dev & 0xffffffff, info.st_ino, info.st_mode, info.st_uid,
                    info.st_nlink, info.st_size, acl)


def drift(info):
    return info.st_mtime_ns, info.st_ctime_ns


class Inventory:
    def __init__(self, fd):
        self.fd = fd
        libc = ctypes.CDLL(None, use_errno=True)
        self.get_acl = libc.acl_get_fd_np
        self.get_acl.argtypes = (ctypes.c_int, ctypes.c_int)
        self.get_acl.restype = ctypes.c_void_p
        self.free_acl = libc.acl_free
        self.free_acl.argtypes = (ctypes.c_void_p,)
        self.free_acl.restype = ctypes.c_int

    def acl(self, fd):
        ctypes.set_errno(0)
        pointer = self.get_acl(fd, 256)
        if pointer:
            require(self.free_acl(pointer) == 0, "could not release fixture ACL")
            return True
        require(ctypes.get_errno() == errno.ENOENT, "could not inspect fixture ACL")
        return False

    def regular(self, name, info):
        require(info.st_size <= MAX_FILE, "journal inventory entry exceeds fixture bound")
        fd = os.open(name, os.O_RDONLY | OPEN_FLAGS | os.O_NONBLOCK, dir_fd=self.fd)
        try:
            opened = os.fstat(fd)
            require(metadata(opened) == metadata(info) and drift(opened) == drift(info),
                    "journal changed during inventory")
            acl = self.acl(fd)
            data = RaceFiles.read_exact(fd, opened.st_size)
            after = os.fstat(fd)
            require(metadata(after) == metadata(info) and drift(after) == drift(info),
                    "journal changed while reading")
            return Item(Entry(metadata(info, acl), hashlib.sha256(data).digest()), drift(info)), data
        finally:
            os.close(fd)

    def snapshot(self):
        names = os.listdir(self.fd)
        require(len(names) <= 1024, "effects directory entry limit")
        result = {}
        for name in names:
            info = os.stat(name, dir_fd=self.fd, follow_symlinks=False)
            if stat.S_ISREG(info.st_mode):
                result[name], _ = self.regular(name, info)
            elif stat.S_ISLNK(info.st_mode):
                target = os.readlink(name, dir_fd=self.fd)
                after = os.stat(name, dir_fd=self.fd, follow_symlinks=False)
                require(metadata(info) == metadata(after) and drift(info) == drift(after),
                        "symlink changed while reading")
                result[name] = Item(Entry(metadata(info), hashlib.sha256(os.fsencode(target)).digest()), drift(info))
            else:
                # The credential store is a separate owner. Keep its directory identity in
                # the effects inventory, independent of transient database locks inside it.
                require(stat.S_ISDIR(info.st_mode) and name == "credentials", "unexpected fixture entry type")
                fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS, dir_fd=self.fd)
                try:
                    require(metadata(os.fstat(fd)) == metadata(info), "credential directory pin changed")
                    value = metadata(info, self.acl(fd))
                finally:
                    os.close(fd)
                result[name] = Item(Entry(value, hashlib.sha256(b"").digest()), ())
        return result


def oracle_inventory(recipe, inventory):
    return {recipe.commit(1, os.fsencode(name)): item.entry for name, item in inventory.items()}


def keys(value, expected, context):
    require(type(value) is dict and set(value) == set(expected), f"inspector field set differs at {context}")


def integers(obj, fields, context):
    for key in fields:
        require(type(obj[key]) is int and obj[key] >= 0, f"invalid inspector integer at {context}.{key}")


def check_digest(value, expected, context):
    require(hmac.compare_digest(digest(value, context), expected), f"inspector digest differs at {context}")


def private_record_metadata(m, identity):
    return ((m.device, m.mode, m.uid, m.links, m.extended_acl) ==
            (identity[0], 0o100600, os.geteuid(), 1, False) and m.inode > 0)


@dataclass(frozen=True)
class Inspection:
    states: dict
    records: dict
    issued_tick: int
    inventory: dict
    locks: tuple


def inspect_snapshot(raw, *, recipe, source, identity, partial=None):
    require(0 < len(raw) <= MAX_FILE and raw.count(b"\n") == 1 and raw.endswith(b"\n"),
            "invalid inspector framing")
    observed = unique_json(raw)
    keys(observed, ("version", "records", "bindings", "entries"), "root")
    require(type(observed["version"]) is int and observed["version"] == 1, "inspector wire version")
    states, bindings, entries = (observed[key] for key in ("records", "bindings", "entries"))
    keys(states, RECORDS, "records")
    keys(entries, recipe.names, "entries")
    require(private_directory(source.fd) == identity and not source.acl(source.fd),
            "independent inspector directory pin differs")
    require(states["Preview"] == "Verified" and states["Resolution"] == "Missing",
            "invalid Preview or Resolution state")
    require(partial is None or (partial in PARTIAL_KINDS and states[partial] == "Partial"
            and states[RECORDS[KINDS[partial] - 2]] == "Verified"), "invalid partial-record control")
    coords = ("uid", "device", "inode", "issued", "expires", "issued_tick")
    keys(bindings, (*coords, *EXTRA.values(), "intent", "confirmation"), "bindings")
    integers(bindings, coords, "bindings")
    require(tuple(bindings[field] for field in coords[:5])
            == (os.geteuid(), *identity, recipe.issued, recipe.expires)
            and bindings["issued_tick"] > 0, "inspector pin or approval clock differs")
    check_digest(bindings["intent"], recipe.commit(2, recipe.intent), "bindings.intent")
    check_digest(bindings["confirmation"], recipe.commit(4, recipe.confirm), "bindings.confirmation")
    for kind, field in EXTRA.items():
        check_digest(bindings[field], recipe.leaves[kind], "bindings." + field)

    inventory = source.snapshot()
    for kind, name in recipe.names.items():
        context = "entries." + kind
        entry = entries[kind]
        require(type(entry) is dict, f"invalid inspector entry at {context}")
        state = entry.get("state")
        require(state in ("Missing", "Partial", "Invalid", "Verified")
                and (kind not in states or states[kind] == state), f"inspector state differs at {context}")
        fields = {"leaf", "state"}
        current = inventory.get(name)
        require((current is None) == (state == "Missing"), f"inspector absence differs at {context}")
        m = current.entry.metadata if current is not None else None
        has_metadata = m is not None and stat.S_ISREG(m.mode) and not m.extended_acl
        if has_metadata:
            fields.add("metadata")
            projected = entry.get("metadata")
            scalars = ("device", "inode", "mode", "uid", "links", "size")
            keys(projected, (*scalars, "extended_acl"), context + ".metadata")
            integers(projected, scalars, context + ".metadata")
            require(projected["extended_acl"] is False and tuple(projected[k] for k in scalars) == m.scalars(),
                    f"inspector stat or ACL differs at {context}.metadata")
        if state in ("Partial", "Verified"):
            require(has_metadata and private_record_metadata(m, identity), f"unsafe inspected inode at {context}")
            if state == "Partial":
                require(kind in PARTIAL_KINDS and kind == partial and m.size == 0,
                        f"partial inode outside exclusive-open hold at {context}")
            else:
                fields.add("fingerprint")
                check_digest(entry.get("fingerprint"), current.entry.fingerprint, context + ".fingerprint")
                if kind in KINDS:
                    fields.update(("commitments", "parent_as_tag", "fields"))
                    require(m.size == RECORD_BYTES and type(entry.get("commitments")) is list
                            and len(entry["commitments"]) == 11, f"wrong record or commitment extent at {context}")
                else:
                    payload = struct.pack("<qq", recipe.issued, recipe.expires) if kind == "Clock" else b""
                    require(m.size == len(payload) and hashlib.sha256(payload).digest() == current.entry.fingerprint,
                            f"clock or lock bytes differ at {context}")
        keys(entry, fields, context)
        check_digest(entry["leaf"], recipe.leaves[kind], context + ".leaf")
    require(entries["Clock"]["state"] == "Verified", "unauthenticated Clock")
    records, tick = check_records(states, entries, inventory, recipe, source, identity)
    require(bindings["issued_tick"] == tick, "inspector integer differs at bindings.issued_tick")
    return Inspection(states, records, tick, inventory,
                      tuple(entries[kind]["state"] for kind in ("Submission", "Resource")))


def read_fixture_bytes(source, inventory, identity, name, size, context):
    item = inventory.get(name)
    require(item is not None and private_record_metadata(item.entry.metadata, identity)
            and item.entry.metadata.size == size, f"invalid independent fixture file at {context}")
    info = os.stat(name, dir_fd=source.fd, follow_symlinks=False)
    require(metadata(info) == item.entry.metadata and drift(info) == item.change,
            f"independent fixture file changed at {context}")
    observed, raw = source.regular(name, info)
    require(observed == item and len(raw) == size, f"independent fixture read differs at {context}")
    return raw


def check_records(states, entries, inventory, recipe, source, identity):
    key = read_fixture_bytes(source, inventory, identity, JOURNAL_KEY, 32, "journal key")
    require(any(key), "empty fixture journal key")
    preview = read_fixture_bytes(source, inventory, identity, recipe.names["Preview"], RECORD_BYTES, "Preview")
    # The issued tick and random synthetic login generation are the only
    # coordinates recovered from disk. The previously issued confirmation
    # authenticates both when the independently assembled Preview is tagged.
    generation = preview[PREVIEW_GENERATION]
    tick, = struct.unpack_from("<q", preview, PREVIEW_TICK_OFFSET)
    require(any(generation) and tick > 0, "missing independently read Preview coordinates")
    plan = recipe.plan(generation)
    c = recipe.commit
    zero = bytes(32)
    previous = bytes(16)
    tags, records = {}, {}
    for name in RECORDS:
        if states[name] != "Verified":
            continue
        entry = entries[name]
        kind = KINDS[name]
        context = "entries." + name
        parent = zero
        if name in PARENTS:
            parent = tags.get(PARENTS[name])
            require(parent is not None, f"missing verified parent at {context}")
        ordinal = int(name in ("Claim", "Receipt"))
        category = 5 if name == "Receipt" else 0
        correlation = b"81" if name == "Receipt" else b""
        wire = recipe.wire if ordinal else zero
        evidence = hashlib.sha256(recipe.response).digest() if name == "Receipt" else zero
        prefix = RECORD_PREFIX.pack(b"NOKOSOC\x01", kind, 1, 18, recipe.intent, previous,
                                    recipe.owner, recipe.rights, generation, recipe.resource, recipe.action,
                                    plan, zero, parent, wire, evidence, recipe.issued, recipe.expires, tick,
                                    1, ordinal, 0, category, len(correlation), correlation)
        tag = hmac.digest(key, prefix, "sha256")
        if name == "Preview":
            require(hmac.compare_digest(tag, recipe.confirm), "reconstructed Preview differs from approval")
        tags[name] = tag

        fields = entry["fields"]
        numeric = {"kind": kind, "family": 1, "operation": 18, "ordinal": ordinal, "phases": 1,
                   "issued": recipe.issued, "expires": recipe.expires, "issued_tick": tick,
                   "category": category, "acknowledged": 0}
        projected = {"correlation": c(13, correlation), "resource": c(15, recipe.resource),
                     "action": c(16, recipe.action), "prefix": c(17, prefix)}
        keys(fields, (*numeric, *projected), context + ".fields")
        integers(fields, numeric, context + ".fields")
        for field, expected in numeric.items():
            require(fields[field] == expected, f"inspector integer differs at {context}.fields.{field}")
        for field, expected in projected.items():
            check_digest(fields[field], expected, f"{context}.fields.{field}")

        values = (recipe.intent, plan, tag, parent, generation, wire, evidence, zero, recipe.owner,
                  recipe.rights, previous)
        commitments = tuple(c(domain, value) for domain, value in enumerate(values, 2))
        for domain, expected in enumerate(commitments, 2):
            check_digest(entry["commitments"][domain - 2], expected, f"{context}.commitments domain {domain}")
        parent_as_tag = c(4, parent)
        check_digest(entry["parent_as_tag"], parent_as_tag, context + ".parent_as_tag")
        fingerprint = hashlib.sha256(prefix + tag).digest()
        require(inventory[recipe.names[name]].entry.fingerprint == fingerprint,
                f"independent file fingerprint differs at {context}")
        records[kind] = Record(recipe.leaves[name], commitments, fingerprint, parent_as_tag)
    return records, tick
