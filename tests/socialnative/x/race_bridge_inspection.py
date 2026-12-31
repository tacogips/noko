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

from race_harness_io import OPEN_FLAGS, RaceFiles, RaceError, require
from race_oracle_files import Entry, Metadata, Record

RECORDS = ("Preview", "Consumed", "Action", "Claim", "Receipt", "Resolution")
KINDS = {name: kind for kind, name in enumerate(RECORDS, 1)}
RECORD_BYTES = 951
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


def digest(value):
    require(type(value) is str and re.fullmatch("[0-9a-f]{64}", value), "invalid inspector digest")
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


def keys(value, expected):
    require(type(value) is dict and set(value) == set(expected), "inspector field set differs")


def integers(obj, fields):
    require(all(type(obj[key]) is int and obj[key] >= 0 for key in fields), "invalid inspector integer")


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
    keys(observed, ("version", "records", "bindings", "entries"))
    require(type(observed["version"]) is int and observed["version"] == 1, "inspector wire version")
    states, bindings, entries = (observed[key] for key in ("records", "bindings", "entries"))
    keys(states, RECORDS)
    keys(entries, recipe.names)
    coords = ("uid", "device", "inode", "issued", "expires", "issued_tick")
    keys(bindings, (*coords, *EXTRA.values(), "intent", "confirmation"))
    integers(bindings, coords)
    require(tuple(bindings[field] for field in coords[:5])
            == (os.geteuid(), *identity, recipe.issued, recipe.expires)
            and bindings["issued_tick"] > 0, "inspector pin or approval clock differs")
    require(digest(bindings["intent"]) == recipe.commit(2, recipe.intent)
            and digest(bindings["confirmation"]) == recipe.commit(4, recipe.confirm),
            "inspector intent or confirmation differs")
    for kind, field in EXTRA.items():
        require(digest(bindings[field]) == recipe.leaves[kind], "inspector bound another leaf")

    inventory = source.snapshot()
    records = {}
    for kind, name in recipe.names.items():
        entry = entries[kind]
        require(type(entry) is dict, "invalid inspector entry")
        state = entry.get("state")
        require(state in ("Missing", "Partial", "Invalid", "Verified")
                and (kind not in states or states[kind] == state)
                and digest(entry["leaf"]) == recipe.leaves[kind], "inspector leaf or state differs")
        fields = {"leaf", "state"}
        current = inventory.get(name)
        require((current is None) == (state == "Missing"), "inspector absence differs from independent inventory")
        if "metadata" in entry:
            fields.add("metadata")
            m = entry["metadata"]
            scalars = ("device", "inode", "mode", "uid", "links", "size")
            keys(m, (*scalars, "extended_acl"))
            integers(m, scalars)
            require(type(m["extended_acl"]) is bool and current is not None
                    and Metadata(*(m[k] for k in scalars), m["extended_acl"]) == current.entry.metadata,
                    "inspector stat or ACL differs from independent inventory")
        if state in ("Partial", "Verified"):
            require("metadata" in fields, "inspector omitted observed inode")
            m = current.entry.metadata
            require((m.device, m.mode, m.uid, m.links, m.extended_acl) ==
                    (identity[0], 0o100600, os.geteuid(), 1, False) and m.inode > 0,
                    "unsafe inspected inode")
            if state == "Partial":
                require(kind == partial and m.size == 0, "partial inode outside exclusive-open hold")
            else:
                fields.add("fingerprint")
                require(digest(entry["fingerprint"]) == current.entry.fingerprint,
                        "inspector fingerprint differs from independent file")
                if kind in KINDS:
                    fields.update(("commitments", "parent_as_tag", "fields"))
                    require(m.size == RECORD_BYTES and type(entry["commitments"]) is list
                            and len(entry["commitments"]) == 11, "wrong packed record or commitment extent")
                    records[KINDS[kind]] = Record(recipe.leaves[kind],
                                                  tuple(digest(v) for v in entry["commitments"]),
                                                  current.entry.fingerprint, digest(entry["parent_as_tag"]))
                else:
                    payload = struct.pack("<qq", recipe.issued, recipe.expires) if kind == "Clock" else b""
                    require(m.size == len(payload) and hashlib.sha256(payload).digest() == current.entry.fingerprint,
                            "clock bytes or persistent lock differ")
        keys(entry, fields)
    require(states["Preview"] == entries["Clock"]["state"] == "Verified", "unauthenticated Preview or clock")
    check_records(records, entries, inventory, recipe, source, bindings["issued_tick"])
    return Inspection(states, records, bindings["issued_tick"], inventory,
                      tuple(entries[kind]["state"] for kind in ("Submission", "Resource")))


def check_records(records, entries, inventory, recipe, source, tick):
    # Generation includes a random synthetic login. Use only that field from the
    # independently pinned Preview, after matching its authenticated fingerprint.
    name = recipe.names["Preview"]
    observed, raw = source.regular(name, os.stat(name, dir_fd=source.fd, follow_symlinks=False))
    require(observed == inventory[name] and len(raw) == RECORD_BYTES, "Preview changed during recipe check")
    generation = raw[108:140]
    require(any(generation), "missing Preview generation")
    plan = recipe.plan(generation)
    parents = {"Consumed": "Preview", "Action": "Consumed", "Claim": "Consumed", "Receipt": "Claim"}
    c = recipe.commit
    zero = bytes(32)
    for kind, record in records.items():
        require(kind < KINDS["Resolution"], "unexpected verified Resolution")
        name = RECORDS[kind - 1]
        fields = entries[name]["fields"]
        numeric = {"kind": kind, "family": 1, "operation": 18, "ordinal": int(name in ("Claim", "Receipt")),
                   "phases": 1, "issued": recipe.issued, "expires": recipe.expires, "issued_tick": tick,
                   "category": 5 if name == "Receipt" else 0, "acknowledged": 0}
        keys(fields, (*numeric, "correlation", "resource", "action"))
        integers(fields, numeric)
        require(all(fields[key] == expected for key, expected in numeric.items())
                and digest(fields["resource"]) == c(15, recipe.resource)
                and digest(fields["action"]) == c(16, recipe.action)
                and digest(fields["correlation"]) == c(13, b"81" if name == "Receipt" else b""),
                "authenticated record coordinates differ from fixture")
        values = record.commitments
        compare = {2: recipe.intent, 3: plan, 6: generation, 7: recipe.wire if name in ("Claim", "Receipt") else zero,
                   8: hashlib.sha256(recipe.response).digest() if name == "Receipt" else zero,
                   9: zero, 10: recipe.owner, 11: recipe.rights, 12: bytes(16)}
        require(all(values[domain - 2] == c(domain, value) for domain, value in compare.items()),
                "authenticated record commitments differ from fixture recipe")
        if name == "Preview":
            require(values[2] == c(4, recipe.confirm) and values[3] == c(5, zero)
                    and record.parent_as_tag == c(4, zero), "Preview tag or parent differs")
        else:
            parent = records.get(KINDS[parents[name]])
            require(parent is not None and record.parent_as_tag == parent.commitments[2],
                    "authenticated record parent differs")
