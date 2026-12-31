#!/usr/bin/env python3
"""Exercise the public Darwin builder and stage adapter with real offline products."""

import argparse
import hashlib
import importlib.util
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import tempfile

REPO = Path(__file__).resolve().parents[3]
ROLES = ("noko-app", "noko", "noko-storage")
STAGE_PATHS = {
    "Contents": 0o755,
    "Contents/Info.plist": 0o644,
    "Contents/MacOS": 0o755,
    "Contents/MacOS/noko": 0o755,
    "Contents/MacOS/noko-app": 0o755,
    "Contents/MacOS/noko-storage": 0o755,
    "Contents/Resources": 0o755,
    "Contents/Resources/NokoAppIcon.icns": 0o644,
}
PURPOSES = (
    "AppleEvents", "Contacts", "Calendars", "CalendarsFullAccess", "Reminders",
    "RemindersFullAccess", "Microphone", "SpeechRecognition",
)


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def run(argv, env, expected=0, timeout=1800, cwd=None):
    result = subprocess.run(
        [os.fspath(value) for value in argv],
        env=env, cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True,
        timeout=timeout, check=False,
    )
    check(result.returncode == expected,
          f"{argv[0].name if isinstance(argv[0], Path) else argv[0]} {argv[1]} "
          f"exited {result.returncode}, expected {expected} {result.stderr[:512]!r}")
    if expected == 0:
        check(result.stderr == b"", f"successful child produced stderr {result.stderr[:512]!r}")
    return result


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def parse_pin(result):
    values = result.stdout.decode("ascii").split()
    check(len(values) == 2 and all(c in "0123456789abcdef" for v in values for c in v), "pin shape")
    check([len(v) for v in values] == [32, 64], "pin lengths")
    return tuple(values)


def inspect_icon(data):
    check(data[:4] == b"icns" and struct.unpack_from(">I", data, 4)[0] == len(data), "ICNS header")
    offset, tags = 8, {}
    while offset < len(data):
        kind, size = struct.unpack_from(">4sI", data, offset)
        check(kind not in tags and 8 <= size <= len(data) - offset, "ICNS entry length or duplicate")
        png = data[offset + 8:offset + size]
        check(png.startswith(b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR"), "ICNS PNG header")
        tags[kind] = struct.unpack_from(">II", png, 16)
        offset += size
    check(tags == {
        b"icp4": (16, 16), b"icp5": (32, 32), b"ic07": (128, 128),
        b"ic08": (256, 256), b"ic09": (512, 512), b"ic10": (1024, 1024),
        b"ic11": (32, 32), b"ic12": (64, 64), b"ic13": (256, 256), b"ic14": (512, 512),
    }, "missing or wrongly sized icon representations")


def image_load_path(command, minimum):
    (offset,) = struct.unpack_from("<I", command, 8)
    check(minimum <= offset < len(command), "Mach-O loader path offset")
    path, terminator, padding = command[offset:].partition(b"\0")
    check(path and terminator and not any(padding), "Mach-O loader path framing")
    return path


def inspect_image(data):
    magic, cpu, subtype, kind, count, command_bytes = struct.unpack_from("<6I", data)
    check((magic, cpu, subtype, kind) == (0xFEEDFACF, 0x0100000C, 0, 2), "thin baseline arm64")
    check(0 < count <= 4096 and 32 + command_bytes <= len(data), "Mach-O command bounds")
    at, build, signatures, linkers = 32, [], [], []
    for _ in range(count):
        check(at + 8 <= 32 + command_bytes, "Mach-O command header bounds")
        command, size = struct.unpack_from("<II", data, at)
        check(size >= 8 and at + size <= 32 + command_bytes and size % 8 == 0, "Mach-O command length")
        payload = data[at:at + size]
        if command == 0x32:
            check(size >= 24, "Mach-O build version size")
            platform, minimum, _, tools = struct.unpack_from("<4I", payload, 8)
            check(size == 24 + tools * 8, "Mach-O build version tools")
            build.append((platform, minimum))
        if command == 0x1D:
            check(size == 16, "Mach-O code signature size")
            signatures.append(struct.unpack_from("<II", payload, 8))
        if command == 0x0E:
            linkers.append(image_load_path(payload, 12))
        if command in (0x0C, 0x20, 0x80000018, 0x8000001F, 0x80000023):
            name = image_load_path(payload, 24)
            check(name.startswith((b"/usr/lib/", b"/System/Library/"))
                  and all(part not in (b"", b".", b"..") for part in name[1:].split(b"/")),
                  "Mach-O system library path")
        check(command not in (0x8000001C, 0x27, 0x2A), "runtime search, injection or source version command")
        at += size
    check(at == 32 + command_bytes and len(build) == len(signatures) == 1, "build/signature command cardinality")
    check(build == [(1, 0x000E0000)], "macOS 14.0 deployment target")
    check(linkers == [b"/usr/lib/dyld"], "Mach-O system dynamic linker")
    offset, size = signatures[0]
    check(at <= offset < len(data) and 0 < size <= len(data) - offset, "signature range")


def inspect_directory(app, source_box, staged_box, pin, number):
    check(stat.S_IMODE(app.lstat().st_mode) == 0o755, "app directory mode")
    observed = {}
    for path in app.rglob("*"):
        info = path.lstat()
        check(stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode), "unexpected entry type")
        if stat.S_ISREG(info.st_mode):
            check(info.st_nlink == 1, "unexpected hard link")
        observed[str(path.relative_to(app))] = stat.S_IMODE(info.st_mode)
    check(observed == STAGE_PATHS, "closed bundle membership and modes")
    for role in ROLES:
        expected = (source_box / role).read_bytes()
        actual = (app / "Contents/MacOS" / role).read_bytes()
        check(expected == actual, f"{role} copy changed")
        inspect_image(actual)
    check(digest((staged_box / "bundle.record").read_bytes()) == pin[1], "independent receipt pin")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    check(info["CFBundlePackageType"] == "APPL" and info["CFBundleExecutable"] == "noko-app", "app identity")
    check(info["CFBundleIdentifier"] == "com.tacogips.noko.app" and info["CFBundleName"] == "Noko"
          and info["CFBundleDisplayName"] == "Noko" and info["CFBundleIconFile"] == "NokoAppIcon", "bundle metadata")
    check(info["CFBundleShortVersionString"] == "0.1.0" and info["CFBundleVersion"] == str(number),
          "short version and build number")
    check(info["LSMinimumSystemVersion"] == "14.0" and info["LSUIElement"] is True
          and info["NSHighResolutionCapable"] is True, "macOS metadata")
    purpose_text = {info[f"NS{name}UsageDescription"] for name in PURPOSES}
    check(len(purpose_text) == 8 and all(isinstance(value, str) and "Noko" in value for value in purpose_text),
          "distinct TCC descriptions")
    inspect_icon((app / "Contents/Resources/NokoAppIcon.icns").read_bytes())


def expect_failed_stage(args, env, workspace, error):
    before = set(workspace.iterdir())
    result = run(args, env, expected=1)
    check(error.encode("ascii") in result.stderr.split(), f"expected {error} {result.stderr!r}")
    check(set(workspace.iterdir()) == before, "refused stage retained or published a generation")


def stage_controls(driver, env, workspace, box, stage_args):
    run([driver, "stage-ungranted", workspace, *stage_args], env, expected=1)
    for role in ROLES:
        path = box / role
        original = path.read_bytes()
        path.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
        try:
            expect_failed_stage([driver, "stage", workspace, *stage_args], env, workspace, "Pin")
        finally:
            path.write_bytes(original)
    storage = box / "noko-storage"
    saved = box.parent / "held storage fixture"
    storage.rename(saved)
    try:
        os.mkfifo(storage, 0o755)
        expect_failed_stage([driver, "stage", workspace, *stage_args], env, workspace, "Identity")
        storage.unlink()
        storage.symlink_to(saved)
        expect_failed_stage([driver, "stage", workspace, *stage_args], env, workspace, "Identity")
        storage.unlink()
        with storage.open("xb") as oversized:
            oversized.truncate(512 * 1024 * 1024 + 1)
        storage.chmod(0o755)
        expect_failed_stage([driver, "stage", workspace, *stage_args], env, workspace, "Bounds")
    finally:
        storage.unlink(missing_ok=True)
        saved.rename(storage)
    icon = stage_args[2]
    icon_data = icon.read_bytes()
    icon.write_bytes(icon_data[:-1])
    try:
        expect_failed_stage([driver, "stage", workspace, *stage_args], env, workspace, "Icon")
        corrupted_icon = [*stage_args[:3], digest(icon_data[:-1])]
        expect_failed_stage([driver, "stage", workspace, *corrupted_icon], env, workspace, "Icon")
    finally:
        icon.write_bytes(icon_data)
    record = box / "build.record"
    original = record.read_bytes()
    command = box / "noko"
    image = command.read_bytes()
    mutated = bytearray(image)
    struct.pack_into("<I", mutated, 8, 2)
    original_hash, mutant_hash = bytes.fromhex(digest(image)), bytes.fromhex(digest(mutated))
    check(original.count(original_hash) == 1, "identify the CLI member digest in the receipt")
    bad_image_record = original.replace(original_hash, mutant_hash)
    command.write_bytes(mutated)
    record.write_bytes(bad_image_record)
    try:
        counterfeit = [stage_args[0], digest(bad_image_record), *stage_args[2:]]
        expect_failed_stage([driver, "stage", workspace, *counterfeit], env, workspace, "Image")
    finally:
        command.write_bytes(image)
        record.write_bytes(original)
    altered = original + b"\0"
    record.write_bytes(altered)
    try:
        expect_failed_stage([driver, "stage", workspace, *stage_args], env, workspace, "Pin")
        counterfeit = [stage_args[0], digest(altered), *stage_args[2:]]
        expect_failed_stage([driver, "stage", workspace, *counterfeit], env, workspace, "Record")
    finally:
        record.write_bytes(original)


def inspect_controls(driver, env, workspace, root, pin, app):
    argv = [driver, "inspect", workspace, *pin, root]
    check(run(argv, env).stdout.endswith(b" 1\n"), "managed inspection")
    surprise = app / "Contents/Resources/a-new-resource"
    surprise.write_bytes(b"fixture")
    try:
        run(argv, env, expected=1)
    finally:
        surprise.unlink()
    leaf = app / "Contents/MacOS/noko"
    alias = root / "hard-link"
    alias.hardlink_to(leaf)
    try:
        run(argv, env, expected=1)
    finally:
        alias.unlink()
    leaf.chmod(0o775)
    try:
        run(argv, env, expected=1)
    finally:
        leaf.chmod(0o755)
    run([driver, "inspect", workspace, *pin, workspace], env, expected=1)
    check(run(argv, env).stdout.endswith(b" 1\n"), "managed readback after restoring fixture")


def relocated_execution(app, version, fixture, env):
    fixture.mkdir(mode=0o700)
    poison = fixture / "path"
    poison.mkdir(mode=0o700)
    marker = fixture / "decoy-started"
    for role in ROLES:
        entry = poison / role
        entry.write_text('#!/bin/sh\nprintf started >"$NOKO_DELIVERY_DECOY"\nexit 89\n', encoding="ascii")
        entry.chmod(0o755)
    child_env = dict(env, PATH=str(poison), NOKO_DELIVERY_DECOY=str(marker))
    bin_dir = app / "Contents/MacOS"
    cli = bin_dir / "noko"
    result = run([cli, "--version"], child_env, timeout=30, cwd=fixture)
    check(result.stdout == f"noko {version} (odin)\n".encode("ascii"), "relocated full CLI version")
    result = run([bin_dir / "noko-app", "--help"], child_env, timeout=30, cwd=fixture)
    check(result.stdout == b"usage: noko-app [--help]\n", "relocated app help")
    result = run([bin_dir / "noko-app", "--bad-delivery-fixture"], child_env, expected=2, timeout=30, cwd=fixture)
    check(result.stdout == b"" and result.stderr == b"usage: noko-app [--help]\n", "early invalid app args")

    run_storage = load_module("delivery_storage_fixture", REPO / "tests/storage_soko/local/run.py")
    run_storage.RUN_DIR = str(fixture)
    state = run_storage.Case("objects")
    try:
        tree = state.tree()
        payload = run_storage.blob(70_000)
        put = run_storage.cli(tree, "put", run_storage.G(), env=child_env, noko=str(cli), key="a/delivery", stdin=payload)
        get = run_storage.cli(tree, "get", run_storage.G(), env=child_env, noko=str(cli), key="a/delivery")
        check(put.code == get.code == 0 and put.err == get.err == b"" and get.out == payload, "relocated real storage round trip")
    finally:
        state.close()
    check(not marker.exists(), "a PATH decoy ran")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--consumer", type=Path, required=True)
    parser.add_argument("--run-dir", type=Path, required=True)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--toolchain", type=Path, required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--source-digest", required=True)
    parser.add_argument("--toolchain-digest", required=True)
    args = parser.parse_args()
    driver = args.consumer.resolve(strict=True)
    run_dir = args.run_dir.resolve(strict=True)
    source, toolchain = args.source.resolve(strict=True), args.toolchain.resolve(strict=True)
    for root in (run_dir, source, toolchain):
        info = root.stat()
        check(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700, "expected a private launcher directory")
    check(source.is_relative_to(run_dir) and toolchain.is_relative_to(run_dir), "fixtures must be inside the private run")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=run_dir, prefix="desktop stage case ") as child:
        private = Path(child)
        workspace, root, home = (private / name for name in ("workspace", "relocated installation", "home"))
        for directory in (workspace, root, home):
            directory.mkdir(mode=0o700)
        env = {name: str(home) for name in (
            "HOME", "TMPDIR", "TMP", "TEMP", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
        )}
        env.update(PATH="", LC_ALL="C")
        run([driver, "wrong-root", workspace], env)
        check(run([driver, "snapshot", source], env).stdout.strip().decode("ascii") == args.source_digest, "source snapshot pin")
        check(run([driver, "snapshot", toolchain], env).stdout.strip().decode("ascii") == args.toolchain_digest, "toolchain snapshot pin")
        assets = load_module("delivery_icon_fixture", REPO / "packaging/desktop/make_stage_icon.py")
        icon = private / "NokoAppIcon.icns"
        icon.write_bytes(assets.make_icon())
        icon_digest = digest(icon.read_bytes())
        build_args = [source, toolchain, args.revision, args.source_digest, args.toolchain_digest]
        run([driver, "build-ungranted", workspace, *build_args, "0.1.0-fixture.a", "1"], env, expected=1)
        bad_inputs = [source, toolchain, args.revision, "ab" * 32, args.toolchain_digest]
        refused = run([driver, "build", workspace, *bad_inputs, "0.1.0-fixture.a", "1"], env, expected=1)
        check(b"Stale" in refused.stderr.split() and not list(workspace.iterdir()), "stale prepared input refused")
        products = []
        preflight = load_module("native_stage_preflight", Path(__file__).with_name("stage_preflight_controls.py"))
        for number, letter in enumerate("ab", 1):
            version = f"0.1.0-fixture.{letter}+offline"
            build_pin = parse_pin(run([driver, "build", workspace, *build_args, version, str(number)], env))
            source_box = workspace / f"build-{build_pin[0]}"
            check(digest((source_box / "build.record").read_bytes()) == build_pin[1], "independent build pin")
            stage_args = [*build_pin, icon, icon_digest]
            if number == 1:
                stage_controls(driver, env, workspace, source_box, stage_args)
                preflight.real_controls(driver, env, workspace, source_box, stage_args, private / "stage syscall controls")
            bundle_pin = parse_pin(run([driver, "stage", workspace, *stage_args], env))
            staged_box = workspace / f"stage-{bundle_pin[0]}"
            denied_allocation = run([driver, "inspect-deny-allocation", workspace, *bundle_pin], env, expected=1)
            check(b"Allocation" in denied_allocation.stderr.split(), "inspection reports an allocation refusal")
            check(run([driver, "inspect", workspace, *bundle_pin], env).stdout == f"{version} {number}\n".encode("ascii"),
                  "stage inspection full identity")
            inspect_directory(staged_box / "Noko.app", source_box, staged_box, bundle_pin, number)
            products.append((version, staged_box, bundle_pin))
        for number, (version, stage, pin) in enumerate(products, 1):
            name = root / "Noko.app"
            shutil.copytree(stage / "Noko.app", name)
            shutil.copy2(stage / "bundle.record", root / f"bundle-{pin[0]}")
            if number == 1:
                inspect_controls(driver, env, workspace, root, pin, name)
            relocated_execution(name, version, private / f"probes {number}", env)
            name.rename(root / f"checked generation {number}")
    print("built, staged, inspected, and exercised two relocated private generations")


if __name__ == "__main__":
    main()
