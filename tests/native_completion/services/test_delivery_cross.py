"""Send the offline selection fixture's exact emitted log through readback."""

from hashlib import sha256
import json
import os
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import unittest

import delivery_readback
from test_delivery_selection import DEPENDENCIES, Fixture, RECORD_PREFIX, SIDECAR_PREFIX


def node_id(path):
    info = path.stat()
    return struct.pack(">QQ", info.st_dev & 0xFFFFFFFF, info.st_ino)


def fingerprint(path):
    info = path.stat()
    return {
        "path_hex": os.fsencode(path).hex(),
        "identity": [info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid, info.st_nlink,
                     info.st_size, info.st_mtime_ns, info.st_ctime_ns, info.st_flags],
        "sha256": sha256(path.read_bytes()).hexdigest(),
    }


def wire(value):
    return json.dumps(value, separators=(",", ":")).encode("ascii") + b"\n"


class DeliveryCrossTest(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory(prefix="delivery cross "))).resolve()
        fixture = Fixture(root)
        self.log = root / "private.log"
        self.anchor_file = root / "anchors.json"

        # The outer launcher names its product `command`. Set that input name
        # before CheckedRun opens it so every emitted path is measured as-is.
        fixture.product = fixture.product.rename(root / "command")
        self.anchors = {
            # Synthetic scope and snapshots for this invocation only.
            "scope": "rehearsal",
            "release": False,
            "revision": fixture.revision,
            "source_digest": fixture.snapshots[fixture.source].hex(),
            "toolchain_digest": fixture.snapshots[fixture.toolchain].hex(),
            "toolchain_path_hex": os.fsencode(fixture.toolchain).hex(),
            "dependency_digests": {name.decode("ascii"): digest.hex()
                                   for name, digest in zip(DEPENDENCIES, fixture.dep_pins)},
            "command": fingerprint(fixture.product),
            "icon": {"length": len(fixture.icon), "sha256": sha256(fixture.icon).hexdigest()},
        }

        def journey(run, setup):
            # Use the allocated caller/run values and stat the owned directories
            # directly, before selection. The fixture has no outer launch receipt.
            workspace = run.path / "workspace"
            roots = (run.path, workspace, run.path / "install", fixture.source, fixture.toolchain)
            ids = b"".join(map(node_id, roots))
            self.anchors.update(
                script=fingerprint(fixture.work / "offline-command"),
                parent=os.getpid(), group=os.getpgrp(),
                workspace_path_hex=os.fsencode(workspace).hex(),
                workspace_id=node_id(workspace).hex(),
                run_correlation=sha256(run.caller + run.run + ids).hexdigest(),
            )
            fixture.journey(run, setup)

        status, output, errors, sink = fixture.main(journey=journey)
        self.assertEqual((status, errors), (0, ""))
        fixture.check_closed()
        # Fixture.main captures text and raw writes separately. delivery.main
        # flushes its last text line before emitting the two raw lines.
        self.output = output.encode("utf-8")
        raw = sink.getvalue()
        self.observations = raw.splitlines(keepends=True)
        self.assertEqual(len(self.observations), 2)
        sidecars = [line for line in self.output.splitlines(keepends=True)
                    if line.startswith(SIDECAR_PREFIX.encode("ascii"))]
        self.assertEqual(len(sidecars), 2)
        self.anchors["sidecar_sha256"] = [sha256(line).hexdigest() for line in sidecars]
        self.original = self.output + raw
        self.anchors["log_sha256"] = sha256(self.original).hexdigest()
        self.waits = fixture.waits

    def supply(self, log, anchors):
        for path, raw in ((self.log, log), (self.anchor_file, wire(anchors))):
            with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as stream:
                stream.write(raw)

    def test_readback_accepts_original_emission(self):
        self.supply(self.original, self.anchors)
        delivery_readback.readback(self.log, self.anchor_file)

        self.assertEqual(len(self.waits), 6)
        for index, line in enumerate(self.observations):
            self.assertTrue(line.startswith(RECORD_PREFIX))
            waited = json.loads(line[len(RECORD_PREFIX):])["waited"]
            for offset, verb in enumerate(("build", "stage", "inspect")):
                result = waited[verb]["result"]
                self.assertEqual((result["exit"], bytes.fromhex(result["stdout"]["hex"]),
                                  bytes.fromhex(result["stderr"]["hex"])), self.waits[3 * index + offset].result)

    def test_readback_refuses_mutated_observations(self):
        for index, field in ((0, "source_digest"), (1, "workspace_alias"),
                             (0, "channel_eof"), (1, "formatter_changes")):
            with self.subTest(fixture=index + 1, field=field):
                lines = self.observations.copy()
                row = json.loads(lines[index][len(RECORD_PREFIX):])
                if field == "source_digest":
                    row["source_digest"] = "ab" * 32
                elif field == "workspace_alias":
                    row["build"]["directory_id"] = self.anchors["workspace_id"]
                elif field == "channel_eof":
                    row["waited"]["inspect"]["channel_eof"] = False
                else:
                    stdout = row["waited"]["stage"]["result"]["stdout"]
                    formatter = json.loads(bytes.fromhex(stdout["hex"]))
                    formatter["changes"] = None
                    raw = wire(formatter)
                    stdout.update(length=len(raw), sha256=sha256(raw).hexdigest(), hex=raw.hex())
                lines[index] = RECORD_PREFIX + wire(row)
                log = self.output + b"".join(lines)
                # Repin only the mutated log transport so the semantic checks
                # and the untouched fixture/sidecar anchors must reject it.
                self.supply(log, {**self.anchors, "log_sha256": sha256(log).hexdigest()})
                with self.assertRaises(delivery_readback.Refused):
                    delivery_readback.readback(self.log, self.anchor_file)
