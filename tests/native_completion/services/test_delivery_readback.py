"""Independent byte vectors for the offline delivery evidence reader."""

from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
from hashlib import sha256
from io import StringIO
import json
import os
from pathlib import Path
import struct
import tempfile
import unittest

import delivery_readback as reader


SIDECAR = b"Native stage sidecar "
OBSERVATION = b"Native delivery observation "
COMMAND = b"/private/retained binaries/command"
SCRIPT = b"/private/export/offline-command"
WORKSPACE = b"/private/export/fresh run/workspace"
TOOLCHAIN = b"/private/compiler snapshot"
DEPENDENCIES = {"emaki": "11" * 32, "hako-sqlite": "22" * 32,
                "http-tls": "33" * 32, "soko": "44" * 32}
ICON = {"length": 151, "sha256": "fe" * 32}
SENTINEL = "private-input-sentinel"


def digest(raw):
    return sha256(raw).hexdigest()


def wire(doc):
    return json.dumps(doc, separators=(",", ":")).encode("ascii") + b"\n"


def blob(raw):
    return {"length": len(raw), "sha256": digest(raw), "hex": raw.hex()}


def u32(number):
    return number.to_bytes(4, "big")


def text(value):
    return u32(len(value)) + value


def node(inode):
    return struct.pack(">QQ", 19, inode).hex()


def anchors():
    wrapper = (b"#!/bin/sh\nexec /usr/bin/sandbox-exec -p "
               b"'(version 1) (allow default) (deny network*)' "
               b"'/private/retained binaries/command' \"$@\"\n")

    def fingerprint(path, inode, mode, raw):
        return {"path_hex": path.hex(),
                "identity": [19, inode, mode, 501, 20, 1, len(raw), 913, 217, 0],
                "sha256": digest(raw)}

    return {
        "scope": "rehearsal", "release": False, "revision": "1a" * 20,
        "source_digest": "2b" * 32, "toolchain_digest": "3c" * 32,
        "toolchain_path_hex": TOOLCHAIN.hex(), "dependency_digests": DEPENDENCIES.copy(),
        "run_correlation": "4d" * 32, "workspace_path_hex": WORKSPACE.hex(),
        "workspace_id": node(100), "parent": 900, "group": 900, "icon": ICON.copy(),
        "command": fingerprint(COMMAND, 301, 0o100755, b"synthetic command image"),
        "script": fingerprint(SCRIPT, 305, 0o100700, wrapper),
    }


def inventory(number):
    # Separate synthetic lengths and digests for each image and generation.
    files = {
        "noko-app": (211, digest(b"app" + bytes([number]))),
        "noko": (307, digest(b"cli" + bytes([number]))),
        "noko-storage": (421, digest(b"storage" + bytes([number]))),
    }
    rows = []

    def add(name, kind, role, mode, size=0, pin="00" * 32):
        rows.append({"name": "Contents" + name, "kind": kind, "role": role, "mode": mode,
                     "length": size, "sha256": pin})

    add("", 1, 0, 493)
    add("/Info.plist", 3, 0, 420, 209, digest(b"plist" + bytes([number])))
    add("/MacOS", 1, 0, 493)
    for role, name in ((1, "noko"), (0, "noko-app"), (2, "noko-storage")):
        add("/MacOS/" + name, 2, role, 493, *files[name])
    add("/Resources", 1, 0, 493)
    add("/Resources/NokoAppIcon.icns", 4, 0, 420, ICON["length"], ICON["sha256"])
    return rows, files


def member(name, kind, role, mode, size, pin):
    return (text(name.encode("ascii")) + u32(kind) + u32(role) + u32(mode)
            + size.to_bytes(8, "big") + bytes.fromhex(pin))


def build_record(generation, version, fixture, files):
    out = bytearray(text(b"noko-desktop-build/v1") + generation + fixture)
    out.extend(text(b"1a" * 20) + bytes.fromhex("2b" * 32 + "3c" * 32))
    out.extend(u32(1) + text(b"darwin_arm64") + u32(4))
    for name, pin in DEPENDENCIES.items():
        out.extend(text(name.encode("ascii")) + bytes.fromhex(pin))
    package_checks = (
        b"main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen",
        b"main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli,storagecli",
        b"main,storage",
    )
    for role, name in enumerate(("noko-app", "noko", "noko-storage")):
        app = name.encode("ascii")
        pending = WORKSPACE + b"/.build-" + generation.hex().encode("ascii") + b"/" + app
        words = [
            TOOLCHAIN + b"/odin", b"build", b"odin/cmd/" + app, b"-target:darwin_arm64",
            b"-minimum-os-version:14.0", b"-thread-count:1", b"-no-rpath",
            b"-extra-linker-flags:-Wl,-no_source_version", b"-vet", b"-vet-nil-deref",
            b"-vet-uninitialized", b"-vet-atomic-access", b"-vet-packages:" + package_checks[role],
            b"-o:none", b"-out:" + pending,
        ]
        if name == "noko":
            words.append(b"-define:NOKO_VERSION=" + version)
        out.extend(u32(len(words)))
        for word in words:
            out.extend(text(word))
        out.extend(member(name, 2, role, 493, *files[name]))
    return bytes(out)


def output(verb, expected):
    # Formatter fields in declaration order, including all three empty arrays.
    build = verb == "build"
    return wire({
        "verb": verb, "status": "ok", "version": expected["version"],
        "build_number": expected["build_number"], "sequence": 0,
        "build_pin": expected["build_pin"] if build else "",
        "bundle_pin": "" if build else expected["bundle_pin"],
        "current": "", "previous": "", "state": "",
        "tree_digest": "" if build else expected["tree_digest"],
        "phase": "Unchanged" if verb == "inspect" else "Committed",
        "transaction": "", "review": "", "provisioning": "unprovisioned",
        "decision": "Allow", "primary": "None", "cleanup": "None",
        "passkeys_available": False, "recovery_required": False, "remaining": [],
        "changes": [], "plan": {"artifact": "", "entitlements": "", "cask": "", "actions": []},
    })


def vectors(number, trusted):
    version = {1: b"1.0.0", 2: b"1.1.0"}[number]
    fixture = text(version) + number.to_bytes(8, "big")
    rows, files = inventory(number)
    build_id, stage_id = bytes([number]) * 16, bytes([number + 8]) * 16
    build = build_record(build_id, version, fixture, files)
    members = u32(8) + b"".join(member(
        row["name"], row["kind"], row["role"], row["mode"], row["length"], row["sha256"]
    ) for row in rows)
    tree = sha256(text(b"noko-desktop-tree/v1") + members).digest()
    stage = (text(b"noko-desktop-bundle/v1") + stage_id + sha256(build).digest()
             + fixture + members + tree)
    expected = {"version": version.decode("ascii"), "minimum_build_number": 1,
                "build_number": number, "build_pin": build_id.hex() + ":" + digest(build),
                "bundle_pin": stage_id.hex() + ":" + digest(stage), "tree_digest": tree.hex()}

    def publication(label, generation, inode, raw):
        return {"leaf": label + "-" + generation.hex(), "directory_id": node(inode),
                "record_id": node(inode + 1), "record": blob(raw)}

    def waited(verb, tail, pid, issued, consumed):
        write = verb != "inspect"
        encoded = [word.hex() for word in tail]
        return {
            "spawn_argv_hex": [SCRIPT.hex(), *encoded],
            "command_argv_hex": [COMMAND.hex(), *encoded],
            "argv_sha256": digest(b"".join(word + bytes(1) for word in tail)),
            "parent": 900, "pid": pid, "group": 900, "birth_us": 1000000 + pid,
            "image_hex": COMMAND.hex(), "waited_pid": pid, "wait_status": 0,
            "issued_before": issued, "issued_after": issued + int(write),
            "consumed_before": consumed, "consumed_after": issued + 1 if write else consumed,
            "challenge_accepted": write, "channel_eof": True,
            "result": {"exit": 0, "stdout": blob(output(verb, expected)), "stderr": blob(b"")},
        }

    pid, serial = 1020 + number * 10, number * 10
    waits = {
        "build": waited("build", (b"build", b"--version", version, b"--build-number",
                                  str(number).encode("ascii")), pid, serial, serial - 1),
        "stage": waited("stage", (b"stage", b"--build", expected["build_pin"].encode("ascii")),
                        pid + 2, serial + 1, serial + 1),
        # Intervening recovery consumes two serials before the selected inspect.
        "inspect": waited("inspect", (b"inspect", b"--bundle", expected["bundle_pin"].encode("ascii")),
                          pid + 7, serial + 4, serial + 4),
    }
    common = deepcopy(trusted)
    for key in ("scope", "release", "icon", "parent", "group", "workspace_id"):
        del common[key]
    return {
        **common, "schema": "noko-private-delivery-checked-pair/v1", "close": "closed",
        "fixture_index": number, "expected": expected, "waited": waits, "members": rows,
        "build": publication("build", build_id, 500 + number * 10, build),
        "stage": publication("stage", stage_id, 504 + number * 10, stage),
    }, {
        "bundle_pin": expected["bundle_pin"], "version": expected["version"],
        "build_number": number, "tree_digest": tree.hex(), "result": "matched",
        "record_length": len(stage), "record_hex": stage.hex(),
        "roles": {str(role): {"name": name, "length": files[name][0], "sha256": files[name][1]}
                  for role, name in enumerate(("noko-app", "noko", "noko-storage"))},
    }


class DeliveryReadbackTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.log = Path(temp.name) / "private.log"
        self.anchor_file = Path(temp.name) / "anchors.json"
        self.trusted = anchors()
        pairs = [vectors(index, self.trusted) for index in (1, 2)]
        self.rows, self.sidecars = map(list, zip(*pairs))
        self.sidecar_lines = [SIDECAR + wire(sidecar) for sidecar in self.sidecars]
        self.trusted["sidecar_sha256"] = [digest(line) for line in self.sidecar_lines]
        self.original = self.log_bytes()
        self.trusted["log_sha256"] = digest(self.original)

    def log_bytes(self, rows=None, sidecars=None):
        if rows is None:
            rows = [OBSERVATION + wire(row) for row in self.rows]
        if sidecars is None:
            sidecars = self.sidecar_lines
        return (b"original preceding output\n" + b"intervening control\n".join(sidecars)
                + b"original journey summary\n" + b"".join(rows) + b"outer exporter cleanup\n")

    def write_private(self, path, raw):
        with os.fdopen(os.open(path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600), "wb") as stream:
            stream.write(raw)

    def supply(self, raw=None, trusted=None, *, repin_log=False):
        raw = self.original if raw is None else raw
        trusted = deepcopy(self.trusted if trusted is None else trusted)
        if repin_log:
            trusted["log_sha256"] = digest(raw)
        self.write_private(self.log, raw)
        self.write_private(self.anchor_file, wire(trusted))

    def refuse(self, raw=None, trusted=None, *, repin_log=True):
        self.supply(raw, trusted, repin_log=repin_log)
        with self.assertRaises(reader.Refused) as caught:
            reader.readback(self.log, self.anchor_file)
        self.assertEqual(str(caught.exception), "Private delivery readback refused.")
        self.assertTrue(caught.exception.__suppress_context__ or caught.exception.__context__ is None)

    def test_both_generations_and_the_cli(self):
        self.supply()
        reader.readback(self.log, self.anchor_file)
        out, err = StringIO(), StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = reader.main([self.log, self.anchor_file])
        self.assertEqual(code, 0)
        self.assertIn("Both private delivery observations match", out.getvalue())
        self.assertEqual(err.getvalue(), "")

    def test_missing_external_evidence_and_diagnostics(self):
        out, err = StringIO(), StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            self.assertEqual(reader.main([]), 2)
            self.assertEqual(reader.main([self.log, self.anchor_file]), 2)
            self.supply()
            self.write_private(self.anchor_file, ('{"' + SENTINEL + '": true').encode())
            self.assertEqual(reader.main([self.log, self.anchor_file]), 1)
            self.supply()
            self.anchor_file.unlink()
            self.assertEqual(reader.main([self.log, self.anchor_file]), 2)
        self.assertEqual(out.getvalue(), "")
        self.assertEqual(err.getvalue().splitlines(), [
            "Independent private delivery evidence unavailable.",
            "Independent private delivery evidence unavailable.",
            "Private delivery readback refused.",
            "Independent private delivery evidence unavailable.",
        ])
        self.assertNotIn(SENTINEL, err.getvalue())

    def test_external_anchors_are_checked_individually(self):
        for key, changed in {
            "scope": "services", "release": 0, "revision": "ad" * 20,
            "source_digest": "ee" * 32, "toolchain_digest": "ed" * 32,
            "toolchain_path_hex": b"/other toolchain".hex(),
            "dependency_digests": {**DEPENDENCIES, "soko": "ec" * 32},
            "run_correlation": "e8" * 32, "workspace_path_hex": b"/other work".hex(),
            "workspace_id": struct.pack(">QQ", 20, 100).hex(), "parent": 901, "group": 901,
            "icon": {**ICON, "length": 152},
            "log_sha256": "e9" * 32, "sidecar_sha256": self.trusted["sidecar_sha256"][::-1],
        }.items():
            with self.subTest(key=key):
                self.refuse(trusted={**self.trusted, key: changed}, repin_log=False)
                missing = deepcopy(self.trusted)
                del missing[key]
                self.refuse(trusted=missing, repin_log=False)
        for executable in ("command", "script"):
            for field in ("path_hex", "identity", "sha256"):
                with self.subTest(executable=executable, field=field):
                    trust = deepcopy(self.trusted)
                    trust[executable][field] = {
                        "path_hex": b"/wrong/command".hex(),
                        "identity": [19, 309, 0o100755, 501, 20, 1, 23, 913, 217, 0],
                        "sha256": "10" * 32,
                    }[field]
                    self.refuse(trusted=trust)

    def test_wrong_duplicate_and_stale_generations(self):
        first, second = [OBSERVATION + wire(row) for row in self.rows]
        for rows in ([], [first], [second], [second, first], [first, first], [second, second],
                     [first, second, first], [first, b"noise " + second]):
            with self.subTest(count=len(rows)):
                self.refuse(self.log_bytes(rows))
        for index in (0, 1):
            stale = deepcopy(self.rows)
            stale[index]["run_correlation"] = "d9" * 32
            self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in stale]))
            stale = deepcopy(self.rows)
            stale[index]["expected"]["bundle_pin"] = self.rows[1 - index]["expected"]["bundle_pin"]
            self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in stale]))
        self.refuse(self.original + b"other run trailer\n", repin_log=False)

    def test_sidecars_are_original_and_cross_checked(self):
        a, b = self.sidecar_lines
        for lines in ([a], [b, a], [a, a], [a, b, b]):
            self.refuse(self.log_bytes(sidecars=lines))
        for index in (0, 1):
            for field, value in (
                ("record_length", True), ("record_hex", "00"), ("result", "refused"),
                ("bundle_pin", self.sidecars[1 - index]["bundle_pin"]),
                ("roles", self.sidecars[1 - index]["roles"]),
            ):
                with self.subTest(index=index, field=field):
                    lines = self.sidecar_lines.copy()
                    lines[index] = SIDECAR + wire({**self.sidecars[index], field: value})
                    self.refuse(self.log_bytes(sidecars=lines))
                    # Even a correctly pinned but inconsistent sidecar fails.
                    trusted = {**self.trusted, "sidecar_sha256": [digest(line) for line in lines]}
                    self.refuse(self.log_bytes(sidecars=lines), trusted)

    def test_framing_duplicates_types_and_bounds(self):
        for index in (0, 1):
            encoded = [OBSERVATION + wire(row) for row in self.rows]
            good = encoded[index]
            body = good[len(OBSERVATION):]
            for bad in (
                good[:-1], good[:-1] + b"\r\n", good[:len(good) // 2] + b"\n",
                OBSERVATION + b' ' + body, OBSERVATION + b'\xff' + body,
                OBSERVATION + b'{"fixture\\u005findex":1,' + body[1:],
                good.replace(b'"length":0', b'"length":0,"length":0', 1),
                good.replace(b'"length":0', b'"length":' + b"9" * 50, 1),
                good.replace(b'"length":0', b'"length":NaN', 1),
                good.replace(b'"length":0', b'"length":-0', 1),
                OBSERVATION + b'{"x":' + b"[" * 2000 + b"]" * 2000 + b"}\n",
            ):
                with self.subTest(index=index, size=len(bad)):
                    changed = encoded.copy()
                    changed[index] = bad
                    self.refuse(self.log_bytes(changed))
        self.refuse(self.original[:-1])
        self.refuse(b"x" * (4 * 1024 * 1024) + b"\n" + self.original)
        self.supply()
        self.write_private(self.anchor_file, b" " * 16385)
        with self.assertRaises(reader.Refused):
            reader.readback(self.log, self.anchor_file)
        self.supply()
        with self.log.open("r+b") as stream:
            stream.truncate(64 * 1024 * 1024 + 1)
        with self.assertRaises(reader.Refused):
            reader.readback(self.log, self.anchor_file)

    def test_each_wait_and_raw_formatter_row(self):
        for index in (0, 1):
            for verb in ("build", "stage", "inspect"):
                original = self.rows[index]["waited"][verb]
                changes = {
                    "spawn_argv_hex": [COMMAND.hex(), *original["spawn_argv_hex"][1:]],
                    "command_argv_hex": [SCRIPT.hex(), *original["command_argv_hex"][1:]],
                    "argv_sha256": "22" * 32, "image_hex": SCRIPT.hex(), "waited_pid": 777,
                    "parent": 777, "group": 777, "pid": True, "birth_us": 0, "wait_status": 9,
                    "issued_before": 0, "issued_after": 0, "consumed_after": 0, "consumed_before": True,
                    "challenge_accepted": not original["challenge_accepted"], "channel_eof": 1,
                }
                for field, value in changes.items():
                    with self.subTest(index=index, verb=verb, field=field):
                        rows = deepcopy(self.rows)
                        rows[index]["waited"][verb][field] = value
                        self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in rows]))
                good = bytes.fromhex(original["result"]["stdout"]["hex"])
                stale = self.rows[1 - index]["waited"][verb]["result"]["stdout"]
                for field, value in (
                    ("exit", False), ("exit", 1), ("stderr", blob(SENTINEL.encode())),
                    ("stdout", stale), ("stdout", blob(good[:-1])), ("stdout", blob(good[:-1] + b"\r\n")),
                    ("stdout", blob(good.replace(b'"changes":[]', b'"changes":null'))),
                    ("stdout", blob(good.replace(b'"changes":[]', b'"changes":[],"changes":[]'))),
                    ("stdout", blob(good.replace(b'"sequence":0', b'"sequence":false'))),
                    ("stdout", blob(b"x" * 262145)),
                    ("stdout", {**blob(good), "length": True}),
                    ("stdout", {**blob(good), "hex": good.hex()[:-1]}),
                ):
                    with self.subTest(index=index, verb=verb, field=field):
                        rows = deepcopy(self.rows)
                        rows[index]["waited"][verb]["result"][field] = value
                        self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in rows]))

    def test_cross_generation_children_serials_and_publication_aliases(self):
        for key in ("pid", "serial", "node", "generation"):
            with self.subTest(key=key):
                rows = deepcopy(self.rows)
                early = rows[0]["waited"]["inspect"]
                later = rows[1]["waited"]["build"]
                if key == "pid":
                    for field in ("pid", "waited_pid", "birth_us"):
                        later[field] = early[field]
                elif key == "serial":
                    later.update(issued_before=1, issued_after=2, consumed_before=1, consumed_after=2)
                elif key == "node":
                    rows[1]["build"]["record_id"] = rows[0]["stage"]["directory_id"]
                else:
                    rows[1]["build"]["leaf"] = rows[0]["build"]["leaf"]
                self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in rows]))

    def test_coherent_wrong_argv_and_stale_bundle_substitutions(self):
        for index in (0, 1):
            rows = deepcopy(self.rows)
            original = rows[index]
            for verb, tail in (
                ("build", [b"build", b"--version", b"1.9.0", b"--build-number", b"1"]),
                ("stage", [b"stage", b"--build", self.rows[1 - index]["expected"]["build_pin"].encode()]),
                ("inspect", [b"inspect", b"--bundle", self.rows[1 - index]["expected"]["bundle_pin"].encode()]),
            ):
                with self.subTest(index=index, verb=verb):
                    changed = deepcopy(original)
                    row = changed["waited"][verb]
                    row["argv_sha256"] = digest(b"\0".join(tail) + b"\0")
                    for key in ("spawn_argv_hex", "command_argv_hex"):
                        row[key][1:] = [word.hex() for word in tail]
                    rows[index] = changed
                    self.refuse(self.log_bytes([OBSERVATION + wire(entry) for entry in rows]))

            # Change the stage generation and every dependent result,
            # including the stage sidecar and the actual inspect vector.
            changed = deepcopy(original)
            stage = changed["stage"]
            raw = bytes.fromhex(stage["record"]["hex"])
            offset = len(text(b"noko-desktop-bundle/v1"))
            new_id = bytes([120 + index]) * 16
            raw = raw[:offset] + new_id + raw[offset + 16:]
            stage["record"] = blob(raw)
            stage["leaf"] = "stage-" + new_id.hex()
            pin = new_id.hex() + ":" + digest(raw)
            changed["expected"]["bundle_pin"] = pin
            inspect = changed["waited"]["inspect"]
            for key in ("command_argv_hex", "spawn_argv_hex"):
                inspect[key][-1] = pin.encode("ascii").hex()
            inspect["argv_sha256"] = digest(b"inspect\0--bundle\0" + pin.encode("ascii") + b"\0")
            for verb in ("stage", "inspect"):
                changed["waited"][verb]["result"]["stdout"] = blob(output(verb, changed["expected"]))
            rows[index] = changed
            sidecars = self.sidecar_lines.copy()
            sidecars[index] = SIDECAR + wire({
                **self.sidecars[index], "bundle_pin": pin, "record_hex": raw.hex(),
            })
            self.refuse(self.log_bytes([OBSERVATION + wire(entry) for entry in rows], sidecars))

    def test_publications_have_exact_contents_and_layout(self):
        for index in (0, 1):
            for which in ("build", "stage"):
                raw = bytes.fromhex(self.rows[index][which]["record"]["hex"])
                for changed in (
                    raw[:-1], raw + b"\0", b"\xff" * 4 + raw[4:],
                    raw[:55] + bytes([raw[55] ^ 1]) + raw[56:],
                    raw.replace(b"-o:none", b"-o:speed") if which == "build"
                    else raw[:-32] + bytes.fromhex(self.rows[1 - index]["expected"]["tree_digest"]),
                ):
                    with self.subTest(index=index, which=which, size=len(changed)):
                        rows = deepcopy(self.rows)
                        rows[index][which]["record"] = blob(changed)
                        self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in rows]))
                rows = deepcopy(self.rows)
                rows[index][which]["record_id"] = rows[index][which]["directory_id"]
                self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in rows]))

            for member_index, field, value in (
                (0, "length", False), (0, "sha256", "11" * 32), (1, "length", 262145),
                (3, "length", 512 * 1024 * 1024 + 1), (3, "role", 0), (4, "mode", 420),
                (7, "sha256", "ba" * 32), (7, "length", 16 * 1024 * 1024 + 1),
            ):
                with self.subTest(index=index, member=member_index, field=field):
                    rows = deepcopy(self.rows)
                    rows[index]["members"][member_index][field] = value
                    self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in rows]))

    def test_closed_shapes_and_private_input_files(self):
        for field in ("close", "schema", "expected", "waited", "members"):
            rows = deepcopy(self.rows)
            rows[1][field] = SENTINEL
            self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in rows]))
        rows = deepcopy(self.rows)
        rows[1]["expected"][SENTINEL] = True
        self.refuse(self.log_bytes([OBSERVATION + wire(row) for row in rows]))
        self.supply()
        self.log.chmod(0o644)
        with self.assertRaises(reader.Refused):
            reader.readback(self.log, self.anchor_file)
        self.log.unlink()
        self.log.symlink_to(self.anchor_file)
        with self.assertRaises(reader.Refused):
            reader.readback(self.log, self.anchor_file)


if __name__ == "__main__":
    unittest.main()
