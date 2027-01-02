"""CPU-only tests of the rehearsal sidecar comparison and retained evidence."""

from contextlib import redirect_stdout
import hashlib
from io import StringIO
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest

import delivery


fixture = delivery.load("delivery_managed_controls", "managed/launcher_controls.py")
PREFIX = "Native stage sidecar "
ROLES = ("noko-app", "noko", "noko-storage")


class DeliverySidecarTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "workspace").mkdir(mode=0o700)
        image = root / "app-image"
        image.write_bytes(b"synthetic app image")
        pin, app = fixture.write_record(SimpleNamespace(path=root), 1, image)
        self.sidecar = app.parent / "bundle.record"
        self.record = self.sidecar.read_bytes()
        self.stage = {"bundle_pin": pin, "version": "1.0.0", "build_number": 1,
                      "tree_digest": self.record[-32:].hex()}
        self.images = app / "Contents/MacOS"
        self.log = self.enterContext(redirect_stdout(StringIO()))

    def measure_roles(self):
        roles = {}
        for role, name in enumerate(ROLES):
            data = (self.images / name).read_bytes()
            roles[role] = (len(data), hashlib.sha256(data).digest())
        return roles

    def evidence(self):
        line, = self.log.getvalue().splitlines()
        self.assertTrue(line.startswith(PREFIX))
        return json.loads(line[len(PREFIX):])

    def refuse(self, expected, record):
        with self.assertRaisesRegex(ValueError, expected):
            delivery.record_stage_sidecar(self.sidecar, self.stage, self.measure_roles())
        evidence = self.evidence()
        self.assertEqual(evidence["result"], "refused")
        self.assertRegex(evidence["error"], expected)
        self.assertEqual(evidence["bundle_pin"], self.stage["bundle_pin"])
        self.assertEqual(bytes.fromhex(evidence["record_hex"]), record)

    def write_malformed(self, record):
        self.sidecar.write_bytes(record)
        # A synthetic matching pin reaches the decoder's framing checks.
        generation = self.stage["bundle_pin"].split(":")[0]
        self.stage["bundle_pin"] = generation + ":" + hashlib.sha256(record).hexdigest()

    def test_retains_exact_sidecar_and_native_facts(self):
        measured = self.measure_roles()
        self.assertEqual(delivery.record_stage_sidecar(self.sidecar, self.stage, measured), self.record)
        evidence = self.evidence()
        self.assertEqual(evidence, {
            **self.stage, "result": "matched", "record_length": len(self.record),
            "record_hex": self.record.hex(),
            "roles": {str(role): {"name": name, "length": measured[role][0],
                                  "sha256": measured[role][1].hex()}
                      for role, name in enumerate(ROLES)},
        })

    def test_refuses_changed_record_bytes(self):
        changed = self.record[:-1] + bytes([self.record[-1] ^ 1])
        self.sidecar.write_bytes(changed)
        self.refuse("bundle record digest changed", changed)

    def test_refuses_changed_pin(self):
        _, digest = self.stage["bundle_pin"].split(":")
        self.stage["bundle_pin"] = "02" * 16 + ":" + digest
        self.refuse("bundle generation differs from selected pin", self.record)

    def test_refuses_swapped_role_facts(self):
        app, cli = (self.images / role for role in ROLES[:2])
        app_bytes, cli_bytes = app.read_bytes(), cli.read_bytes()
        app.write_bytes(cli_bytes)
        cli.write_bytes(app_bytes)
        self.refuse("roles differ from measured staged images", self.record)

    def test_refuses_changed_image_bytes(self):
        storage = self.images / "noko-storage"
        data = storage.read_bytes()
        storage.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
        self.refuse("roles differ from measured staged images", self.record)

    def test_refuses_truncated_record(self):
        truncated = self.record[:-1]
        self.write_malformed(truncated)
        self.refuse("truncated bundle record", truncated)

    def test_refuses_trailing_byte(self):
        trailing = self.record + b"\0"
        self.write_malformed(trailing)
        self.refuse("invalid bundle tail", trailing)

    def test_refuses_native_tree_digest_mismatch(self):
        self.stage["tree_digest"] = bytes(32).hex()
        self.refuse("tree digest differs from the native stage result", self.record)

    def test_refuses_oversized_record_without_retaining_it(self):
        self.sidecar.write_bytes(bytes(delivery.MAX_RECORD + 2))
        with self.assertRaisesRegex(ValueError, "exceeds the read bound"):
            delivery.record_stage_sidecar(self.sidecar, self.stage, self.measure_roles())
        evidence = self.evidence()
        self.assertEqual(evidence["result"], "refused")
        self.assertEqual(evidence["record_length"], delivery.MAX_RECORD + 1)
        self.assertNotIn("record_hex", evidence)


if __name__ == "__main__":
    unittest.main()
