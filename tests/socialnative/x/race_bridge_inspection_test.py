"""Offline controls for the native X inspector v1 wire contract."""

from copy import deepcopy
import hashlib
import hmac
import json
import os
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest

from race_bridge_inspection import Inventory, Recipe, inspect_snapshot
from race_harness_io import RaceError


KEY = b"k" * 32
NONCE = b"n" * 32
GENERATION = b"g" * 32
ISSUED = 1767441600
TICK = 98765432100
NAMES = ("Preview", "Consumed", "Action", "Claim", "Receipt", "Resolution")


def scoped(domain, payload):
    return hmac.digest(NONCE, bytes([domain]) + payload, "sha256").hex()


def seal(prefix):
    return bytes(prefix) + hmac.digest(KEY, prefix, "sha256")


class ACLFreeFixture(Inventory):
    def __init__(self, fd):
        self.fd = fd

    def acl(self, fd):
        return False


class InspectorWireTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        info = os.fstat(fd)
        self.source = ACLFreeFixture(fd)
        self.identity = info.st_dev & 0xffffffff, info.st_ino
        fixture = SimpleNamespace(id=18, name="create_post", method="POST", path="/2/tweets",
                                  arguments={"text": "Hi"}, body={"text": "Hi"}, selected={"id": "81"},
                                  provider={"data": {"id": "81", "text": "Hi"}})
        self.recipe = Recipe(fixture, "12" * 16, "ab" * 32, ISSUED, NONCE)
        template = bytearray(919)
        template[:12] = b"NOKOSOC\x01\x01\x01\x12\x00"
        template[12:28] = b"\x12" * 16
        template[44:236] = (self.recipe.owner + self.recipe.rights + GENERATION + self.recipe.resource
                            + self.recipe.action + self.recipe.plan(GENERATION))
        struct.pack_into("<qqqI", template, 364, ISSUED, ISSUED + 300, TICK, 1)
        self.data = {"Preview": seal(template)}
        self.recipe = Recipe(fixture, "12" * 16, self.data["Preview"][919:].hex(), ISSUED, NONCE)
        for kind, (name, parent) in enumerate(zip(NAMES[1:], ("Preview", "Consumed", "Consumed", "Claim")), 2):
            prefix = bytearray(template)
            prefix[8] = kind
            prefix[268:300] = self.data[parent][919:]
            if kind >= 4:
                prefix[300:332] = self.recipe.wire
                struct.pack_into("<I", prefix, 392, 1)
            if kind == 5:
                prefix[332:364] = hashlib.sha256(b'{"data": {"id": "81", "text": "Hi"}}').digest()
                prefix[404:409] = b"\x05\x02\x0081"
            self.data[name] = seal(prefix)
        self.data.update(Clock=struct.pack("<qq", ISSUED, ISSUED + 300), Submission=b"", Resource=b"")
        self.write("x-journal-key", KEY)
        for kind, payload in self.data.items():
            self.write(self.recipe.names[kind], payload)

    def write(self, name, payload):
        path = self.root / name
        path.write_bytes(payload)
        path.chmod(0o600)

    def project(self):
        bindings = dict(uid=os.geteuid(), device=self.identity[0], inode=self.identity[1], issued=ISSUED,
                        expires=ISSUED + 300, issued_tick=TICK, intent=scoped(2, b"\x12" * 16),
                        confirmation=scoped(4, self.recipe.confirm))
        entries = {}
        for kind, name in self.recipe.names.items():
            entry = entries[kind] = dict(leaf=scoped(1, name.encode()), state="Missing")
            if kind not in self.data:
                continue
            payload = self.data[kind]
            info = (self.root / name).stat()
            entry.update(state="Verified", fingerprint=hashlib.sha256(payload).hexdigest(),
                         metadata=dict(device=info.st_dev & 0xffffffff, inode=info.st_ino, mode=info.st_mode,
                                       uid=info.st_uid, links=info.st_nlink, size=info.st_size, extended_acl=False))
            if kind not in NAMES:
                continue
            values = [payload[a:b] for a, b in ((12, 28), (204, 236), (919, 951), (268, 300), (108, 140),
                                                (300, 332), (332, 364), (236, 268), (44, 76), (76, 108), (28, 44))]
            correlation = b"81" if kind == "Receipt" else b""
            entry.update(commitments=[scoped(domain, value) for domain, value in enumerate(values, 2)],
                         parent_as_tag=scoped(4, payload[268:300]),
                         fields=dict(kind=payload[8], family=1, operation=18, ordinal=int(payload[8] >= 4),
                                     phases=1, issued=ISSUED, expires=ISSUED + 300, issued_tick=TICK,
                                     category=payload[404], acknowledged=0, correlation=scoped(13, correlation),
                                     resource=scoped(15, payload[140:172]), action=scoped(16, payload[172:204]),
                                     prefix=scoped(17, payload[:919])))
        bindings.update({field: entries[kind]["leaf"] for field, kind in (
            ("clock", "Clock"), ("submission", "Submission"), ("resource", "Resource"),
            ("resolution", "Resolution"), ("fault_consumed", "Consumed"))})
        return dict(version=1, records={name: entries[name]["state"] for name in NAMES},
                    bindings=bindings, entries=entries)

    def inspect(self, wire, *, partial=None):
        return inspect_snapshot(json.dumps(wire).encode() + b"\n", recipe=self.recipe,
                                source=self.source, identity=self.identity, partial=partial)

    def test_accepts_full_native_projection(self):
        snapshot = self.inspect(self.project())
        self.assertEqual(snapshot.issued_tick, TICK)
        self.assertEqual(tuple(snapshot.records), (1, 2, 3, 4, 5))
        self.assertEqual(snapshot.locks, ("Verified", "Verified"))

    def test_requires_prefix_and_rejects_mutated_projections(self):
        wire = self.project()
        for path, value in (
            (("entries", "Preview", "fields", "prefix"), None),
            (("entries", "Claim", "fields", "prefix"), wire["entries"]["Receipt"]["fields"]["prefix"]),
            (("entries", "Receipt", "fields", "issued_tick"), TICK + 1),
            (("entries", "Preview", "metadata", "extended_acl"), 0),
            (("entries", "Receipt", "commitments", 3), "52" * 32),
            (("bindings", "uid"), os.geteuid() + 1),
            (("bindings", "issued_tick"), TICK + 1),
        ):
            with self.subTest(path=path):
                mutant = deepcopy(wire)
                target = mutant
                for component in path[:-1]:
                    target = target[component]
                if value is None:
                    del target[path[-1]]
                else:
                    target[path[-1]] = value
                with self.assertRaises(RaceError):
                    self.inspect(mutant)

    def test_rejects_coherent_projection_of_altered_correlation_padding(self):
        prefix = bytearray(self.data["Receipt"][:919])
        prefix[-1] = 1
        self.data["Receipt"] = seal(prefix)
        self.write(self.recipe.names["Receipt"], self.data["Receipt"])
        with self.assertRaisesRegex(RaceError, r"Receipt\.fields\.prefix$"):
            self.inspect(self.project())

    def test_rejects_retagged_preview_with_replaced_tick(self):
        prefix = bytearray(self.data["Preview"][:919])
        struct.pack_into("<q", prefix, 380, TICK + 1)
        self.data["Preview"] = seal(prefix)
        self.write(self.recipe.names["Preview"], self.data["Preview"])
        wire = self.project()
        wire["bindings"]["issued_tick"] = wire["entries"]["Preview"]["fields"]["issued_tick"] = TICK + 1
        with self.assertRaisesRegex(RaceError, "reconstructed Preview differs from approval"):
            self.inspect(wire)

    def test_exclusive_open_requires_named_partial_and_no_record_projection(self):
        for kind in ("Action", "Claim", "Receipt"):
            (self.root / self.recipe.names[kind]).unlink()
            del self.data[kind]
        wire = self.project()
        entry = wire["entries"]["Consumed"]
        for field in ("fields", "fingerprint", "commitments", "parent_as_tag"):
            del entry[field]
        self.write(self.recipe.names["Consumed"], b"")
        entry["metadata"]["size"] = 0
        entry["state"] = wire["records"]["Consumed"] = "Partial"
        self.assertEqual(tuple(self.inspect(wire, partial="Consumed").records), (1,))
        with self.assertRaisesRegex(RaceError, "outside exclusive-open hold"):
            self.inspect(wire)
        entry["fields"] = {"prefix": scoped(17, b"")}
        with self.assertRaisesRegex(RaceError, r"entries\.Consumed$"):
            self.inspect(wire, partial="Consumed")

    def test_unsafe_lock_retains_metadata_but_rejects_fingerprint(self):
        (self.root / self.recipe.names["Submission"]).chmod(0o644)
        wire = self.project()
        entry = wire["entries"]["Submission"]
        entry["state"] = "Invalid"
        fingerprint = entry.pop("fingerprint")
        self.assertEqual(self.inspect(wire).locks, ("Invalid", "Verified"))
        entry["fingerprint"] = fingerprint
        with self.assertRaisesRegex(RaceError, r"entries\.Submission$"):
            self.inspect(wire)


if __name__ == "__main__":
    unittest.main()
