"""Run the composed delivery journey with additional checks at the native API boundary."""

from collections import Counter
import filecmp
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import stat
import sys
from types import SimpleNamespace
import unittest

ROOT = Path(__file__).resolve().parents[3]
FIXTURES = ROOT / "tests/desktop_delivery"


def load(name, source):
    spec = importlib.util.spec_from_file_location(name, FIXTURES / source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


help_fixture = load("delivery_help", "core/check_help.py")
api = load("delivery_stage", "build_stage/check.py")
command = load("delivery_command", "command/check.py")
from launcher_receipt import MAX_RECORD  # noqa: E402


def sandbox_command(path, binary, blocked=None):
    profile = '(version 1) (allow default) (deny network*)'
    if blocked is not None:
        profile += f' (deny file-write-create (literal {json.dumps(str(blocked), ensure_ascii=False)}))'
    args = ["/usr/bin/sandbox-exec", "-p", profile, str(binary)]
    path.write_text('#!/bin/sh\nexec ' + shlex.join(args) + ' "$@"\n')
    path.chmod(0o700)
    return path


def record_stage_sidecar(path, staged, measured_roles):
    """Keep the bounded decoder input and independent facts in the rehearsal log."""
    pin = staged["bundle_pin"]
    evidence = {
        "bundle_pin": pin,
        "version": staged["version"],
        "build_number": staged["build_number"],
        "tree_digest": staged["tree_digest"],
        "roles": {role: {"name": api.ROLES[role], "length": length, "sha256": digest.hex()}
                  for role, (length, digest) in measured_roles.items()},
    }
    try:
        with open(path, "rb", opener=lambda leaf, flags: os.open(
                leaf, flags | os.O_NOFOLLOW | os.O_NONBLOCK)) as stream:
            info = os.fstat(stream.fileno())
            if (info.st_mode != (stat.S_IFREG | 0o600) or info.st_nlink != 1
                    or info.st_uid != os.geteuid()):
                raise ValueError("bundle record is not a private regular file")
            record = stream.read(MAX_RECORD + 1)
        evidence["record_length"] = len(record)
        if len(record) > MAX_RECORD:
            raise ValueError("bundle record exceeds the read bound")
        evidence["record_hex"] = record.hex()
        if command.bundle_roles(record, pin) != measured_roles:
            raise ValueError("bundle record roles differ from measured staged images")
        if record[-32:].hex() != staged["tree_digest"]:
            raise ValueError("bundle record tree digest differs from the native stage result")
    except (OSError, ValueError) as error:
        evidence.update(result="refused", error=str(error))
        raise
    else:
        evidence["result"] = "matched"
        return record
    finally:
        print("Native stage sidecar " + json.dumps(evidence, sort_keys=True), flush=True)


class CheckedRun(command.OfflineRun):
    """Attach readback and refusal checks to the two real product generations."""

    def __init__(self, setup):
        super().__init__(setup.command, setup.work)
        try:
            self.setup = setup
            self.generations = {}
            self.staged = set()
            self.api_work = self.path / "api-workspace"
            self.api_work.mkdir(mode=0o700)
            self.verify_inputs()
        except BaseException:
            self.handles.close()
            raise

    def driver(self, verb, *args, **options):
        return api.run([self.setup.stage_driver, verb, *args], self.env, **options)

    def verify_inputs(self):
        setup = self.setup
        self.driver("wrong-root", self.api_work)
        for directory, pin in ((setup.source, setup.source_digest), (setup.toolchain, setup.toolchain_digest)):
            assert self.driver("snapshot", directory).stdout == pin.encode("ascii") + b"\n"
        args = [setup.source, setup.toolchain, setup.revision, setup.source_digest,
                setup.toolchain_digest, "1.0.0", "1"]
        refused = self.driver("build-ungranted", self.api_work, *args, expected=1)
        assert b"Authority" in refused.stderr.split()
        args[3] = ("a" if setup.source_digest[0] != "a" else "b") + setup.source_digest[1:]
        refused = self.driver("build", self.api_work, *args, expected=1)
        assert b"Stale" in refused.stderr.split() and not list(self.api_work.iterdir())

    def invoke(self, args, **options):
        outcome = super().invoke(args, **options)
        if outcome[0] == 0 and options.get("authorize"):
            if args[0] == "build":
                self.verify_build(args, json.loads(outcome[1])["build_pin"])
            elif args[0] == "stage":
                self.verify_stage(args[2], json.loads(outcome[1]))
        return outcome

    def verify_build(self, args, pin):
        version, number = args[2], int(args[4])
        generation, digest = pin.split(":")
        assert pin not in self.generations
        box = self.path / "workspace" / ("build-" + generation)
        assert {entry.name for entry in box.iterdir()} == {*api.ROLES, "build.record"}
        assert api.digest((box / "build.record").read_bytes()) == digest
        self.generations[pin] = (version, number, box)
        if number == 1:
            copy = self.api_work / box.name
            shutil.copytree(box, copy)
            icon = self.api_work / "icon.icns"
            icon.write_bytes((self.path / "workspace/NokoAppIcon.icns").read_bytes())
            api.stage_controls(self.setup.stage_driver, self.env, self.api_work, copy,
                               [generation, digest, icon, api.digest(icon.read_bytes())])

    def verify_stage(self, build_pin, staged):
        version, number, build = self.generations[build_pin]
        bundle_pin = staged["bundle_pin"]
        generation, digest = bundle_pin.split(":")
        workspace = self.path / "workspace"
        box = workspace / ("stage-" + generation)
        app = box / "Noko.app"
        assert {entry.name for entry in box.iterdir()} == {"Noko.app", "bundle.record"}
        assert stat.S_IMODE(app.lstat().st_mode) == 0o755
        assert all(member.lstat().st_nlink == 1 for member in app.rglob("*") if member.is_file())
        measured_roles = {}
        for role, name in enumerate(api.ROLES):
            member = app / "Contents/MacOS" / name
            assert filecmp.cmp(build / name, member, shallow=False), name
            image = member.read_bytes()
            api.inspect_image(image)
            measured_roles[role] = (len(image), hashlib.sha256(image).digest())
            del image
        icon = app / "Contents/Resources/NokoAppIcon.icns"
        api.inspect_icon(icon.read_bytes())
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        purposes = {info[f"NS{name}UsageDescription"] for name in api.PURPOSES}
        assert len(purposes) == 8 and all(isinstance(text, str) and "Noko" in text for text in purposes)
        assert info["LSUIElement"] is info["NSHighResolutionCapable"] is True
        refused = self.driver("inspect-deny-allocation", workspace, generation, digest, expected=1)
        assert b"Allocation" in refused.stderr.split()
        inspected = self.driver("inspect", workspace, generation, digest)
        assert inspected.stdout == f"{version} {number}\n".encode("ascii")
        assert (staged["version"], staged["build_number"]) == (version, number)
        sidecar = box / "bundle.record"
        record = record_stage_sidecar(sidecar, staged, measured_roles)
        if number == 1:
            inspect_root = self.path / "api-install"
            inspect_root.mkdir(mode=0o700)
            relocated = inspect_root / "Noko.app"
            shutil.copytree(app, relocated)
            relocated_record = inspect_root / ("bundle-" + generation)
            relocated_record.write_bytes(record)
            shutil.copystat(sidecar, relocated_record)
            api.inspect_controls(self.setup.stage_driver, self.env, workspace, inspect_root,
                                 (generation, digest), relocated)
        assert build_pin not in self.staged
        self.staged.add(build_pin)
        if number == 1:
            self.recover_failed_copy(bundle_pin)

    def recover_failed_copy(self, pin):
        empty = command.status(self)
        target = self.path / "install"
        candidate = target / ".delivery-candidate"
        args = ["install", "--bundle", pin, "--expect", empty["state"]]
        preview, _ = command.observed(self, args)
        assert preview["status"] == "preview" and preview["review"]
        apply = [*args, "--apply", preview["review"]]

        # The fault blocks creation of the first member only. The real adapter
        # has already synced the intent and recorded the candidate directory.
        regular = self.command
        fault = sandbox_command(self.path / "scratch/fail-create", self.setup.product, candidate / "Contents")
        try:
            self.command = fault
            stopped, _ = command.observed(self, apply, exit_code=1, authorize=True)
        finally:
            self.command = regular
        assert stopped["primary"] == "IO" and stopped["cleanup"] == "None", stopped
        assert stopped["recovery_required"] and stopped["remaining"] == ["Candidate"], stopped
        assert stopped["state"] == empty["state"] and stopped["transaction"], stopped
        assert (target / ".delivery-control/state").is_file()
        assert candidate.is_dir() and not list(candidate.iterdir())
        assert not (target / "Noko.app").exists()

        args = ["recover", "--transaction", stopped["transaction"], "--expect", stopped["state"]]
        recovered, reviewed, _ = command.grant_apply(self, args)
        assert recovered["state"] == empty["state"] and recovered["sequence"] == empty["sequence"]
        assert not recovered["recovery_required"] and not recovered["remaining"]
        assert not candidate.exists() and not (target / "Noko.app").exists()
        assert command.status(self)["state"] == empty["state"]
        # Replaying the observed transaction is idempotent only with its
        # recorded transaction and original state; this is a fresh process.
        repeated, _ = command.observed(self, reviewed[:-2])
        assert repeated["state"] == recovered["state"]
        print("Recovered a journaled, incomplete copy of the first real bundle.", flush=True)


def main():
    if len(sys.argv) != 5:
        raise SystemExit("usage: delivery.py WORK COMMAND SIBLING STAGE_DRIVER")
    work, binary, sibling, stage_driver = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    settings = {}
    for name in ("source", "toolchain"):
        value = Path(os.environ[f"NOKO_DELIVERY_{name.upper()}"])
        assert value.is_absolute(), f"{name} must be absolute"
        settings[name] = value.resolve(strict=True)
    for name, pattern in (("source_digest", r"[0-9a-f]{64}"), ("toolchain_digest", r"[0-9a-f]{64}"),
                          ("revision", r"[0-9a-f]{40}")):
        value = os.environ[f"NOKO_DELIVERY_{name.upper()}"]
        assert re.fullmatch(pattern, value) and int(value, 16), name
        settings[name] = value
    gated_command = sandbox_command(work / "offline-command", binary)
    gated_stage = sandbox_command(work / "offline-stage", stage_driver)
    setup = SimpleNamespace(work=work, command=gated_command, product=binary,
                            sibling_consumer=sibling, stage_driver=gated_stage, **settings)

    help_fixture.BINARY = str(gated_command)
    test = help_fixture.DeliveryCommand("test_help_and_usage_before_workspace_access")
    result = unittest.TextTestRunner(verbosity=2).run(unittest.TestSuite([test]))
    assert result.wasSuccessful() and result.testsRun == 1 and not result.skipped
    assert not result.expectedFailures and not result.unexpectedSuccesses

    with CheckedRun(setup) as run:
        print(f"Private delivery run: {run.path}", flush=True)
        command.full_run(run, setup)
        built = Counter((version, number) for version, number, _ in run.generations.values())
        assert built == {("1.0.0", 1): 1, ("1.1.0", 2): 1}
        assert run.staged == run.generations.keys()
    print("Matched two complete native generations and the private installation lifecycle.")


if __name__ == "__main__":
    main()
