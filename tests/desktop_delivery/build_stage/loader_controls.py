#!/usr/bin/env python3
"""Drive native build and stage APIs with independent argv and Mach-O fixtures."""

import argparse
import hashlib
import os
from pathlib import Path
import struct
import sys
import tempfile

# Python isolated mode omits the script directory from the import path.
sys.path.insert(0, os.fspath(Path(__file__).resolve().parent))
from check import REPO, ROLES, check, digest, inspect_image, load_module, parse_pin, run
from stage_preflight_controls import StageControls, archive_case, build_observer, fault_controls, static_controls

REVISION = "1" * 40
VERSION = "1.2.3-rc.7+loader.fixture"
NO_RPATH = b"-no-rpath"
NO_SOURCE_VERSION = b"-extra-linker-flags:-Wl,-no_source_version"
ENTRIES = (b"odin/cmd/noko-app", b"odin/cmd/noko", b"odin/cmd/noko-storage")
VET = (
    b"-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,"
    b"timeline_screen,operations_screen",
    b"-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,"
    b"workview,quotacli,storagecli",
    b"-vet-packages:main,storage",
)
COMPILER = r"""#!/bin/sh
set -eu
if [ "$#" -eq 1 ] && [ "$1" = version ]; then
    printf '%s version dev-2026-12-nightly:709b1cf\n' "$0"
    exit 0
fi
[ "$1" = build ]
capture="${ODIN_ROOT%/*}/argv.${2##*/}"
[ ! -e "$capture" ]
printf '%s\000' "$0" "$@" > "$capture"
pwd -P > "$capture.cwd"
out=
for arg do
    case "$arg" in
        -out:*) out="${arg#-out:}" ;;
    esac
done
[ -n "$out" ]
/bin/cp "$PWD/fixture.macho" "$out"
"""


def text_field(value):
    return struct.pack(">I", len(value)) + value


def argv_field(args):
    return struct.pack(">I", len(args)) + b"".join(map(text_field, args))


class Receipt:
    """Decode v1 bytes and retain spans for replacing single framed fields."""

    def __init__(self, data):
        self.data, self.at = data, 0
        check(self.text() == b"noko-desktop-build/v1", "receipt format")
        self.generation = self.take(16).hex()
        self.version_start = self.at
        self.version = self.text()
        self.version_end = self.at
        (self.number,) = self.unpack(">Q")
        self.revision = self.text()
        self.source, self.toolchain = self.take(32).hex(), self.take(32).hex()
        self.mode_start = self.at
        (self.mode,) = self.unpack(">I")
        check(self.text() == b"darwin_arm64", "receipt target")
        (dependencies,) = self.unpack(">I")
        check(dependencies == 4, "dependency count")
        names = []
        for _ in range(dependencies):
            names.append(self.text())
            check(any(self.take(32)), "dependency pin")
        check(names == [b"emaki", b"hako-sqlite", b"http-tls", b"soko"], "dependency order")
        self.vectors, self.argv_spans, self.image_spans = [], [], []
        for index, leaf in enumerate(ROLES):
            start = self.at
            (count,) = self.unpack(">I")
            check(count == (15, 16, 15)[index], f"{leaf} argc")
            self.vectors.append(tuple(self.text() for _ in range(count)))
            self.argv_spans.append((start, self.at))
            check(self.text() == leaf.encode("ascii"), f"{leaf} member name")
            check(self.unpack(">III") == (2, index, 0o755), f"{leaf} member kind, role and mode")
            start = self.at
            self.unpack(">Q")
            self.take(32)
            self.image_spans.append((start, self.at))
        check(self.at == len(data), "receipt has trailing bytes")

    def take(self, size):
        check(size <= len(self.data) - self.at, "short receipt")
        value = self.data[self.at:self.at + size]
        self.at += size
        return value

    def unpack(self, format_):
        return struct.unpack(format_, self.take(struct.calcsize(format_)))

    def text(self):
        (size,) = self.unpack(">I")
        return self.take(size)

    def replace(self, span, value):
        start, end = span
        return self.data[:start] + value + self.data[end:]


def macho(*extra_commands):
    # Structurally valid for native inspection. The signature payload is a
    # fixture and these files are never used as runnable products.
    name = b"/usr/lib/libSystem.B.dylib\0"
    padded = name.ljust((len(name) + 7) // 8 * 8, b"\0")
    commands = (
        struct.pack("<6I", 0x32, 24, 1, 0x000E0000, 0x000E0000, 0),
        struct.pack("<III20s", 0x0E, 32, 12, b"/usr/lib/dyld\0"),
        struct.pack("<6I", 0x0C, 24 + len(padded), 24, 0, 0, 0) + padded,
        *extra_commands,
    )
    loads = b"".join(commands)
    signature = b"fixture signature"
    offset = 32 + len(loads) + 16
    header = struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, len(commands) + 1, len(loads) + 16, 0, 0)
    return header + loads + struct.pack("<4I", 0x1D, 16, offset, len(signature)) + signature


def forbidden_images():
    rpath = struct.pack("<III20s", 0x8000001C, 32, 12, b"@loader_path\0")
    source_version = struct.pack("<IIQ", 0x2A, 16, 0)
    return (
        ("LC_RPATH", macho(rpath)),
        ("LC_SOURCE_VERSION", macho(source_version)),
        ("both commands", macho(rpath, source_version)),
    )


def vector_mutations(argv, role, other_opt):
    yield "omit -no-rpath", argv[:6] + argv[7:]
    yield "omit extra linker flags", argv[:7] + argv[8:]
    yield "legacy vector", argv[:6] + argv[8:]
    yield "duplicate -no-rpath", argv[:6] + (argv[6],) + argv[6:]
    yield "duplicate extra linker flags", argv[:7] + (argv[7],) + argv[7:]
    yield "duplicate flag at original argc", argv[:7] + (argv[6],) + argv[8:]
    yield "swap flags", argv[:6] + (argv[7], argv[6]) + argv[8:]
    yield "split flag", argv[:7] + (b"-extra-linker-flags:", b"-Wl,-no_source_version") + argv[8:]
    yield "alter -no-rpath", argv[:6] + (b"-No-rpath",) + argv[7:]
    yield "alter linker bytes", argv[:7] + (b"-extra-linker-flags:-Wl, -no_source_version",) + argv[8:]
    yield "append argument", argv + (b"-debug",)
    yield "change optimization", argv[:13] + (other_opt,) + argv[14:]
    yield "change output leaf", argv[:14] + (argv[14].rsplit(b"/", 1)[0] + b"/wrong",) + argv[15:]
    yield "relative output", argv[:14] + (b"-out:" + ROLES[role].encode("ascii"),) + argv[15:]
    yield "relative compiler", (b"./odin",) + argv[1:]
    if role == 1:
        yield "alter CLI version tail", argv[:-1] + (argv[-1] + b".other",)
    else:
        yield "add CLI version to another role", argv + (b"-define:NOKO_VERSION=" + VERSION.encode("ascii"),)


def refused(driver, env, workspace, verb, args, error, label):
    before = set(workspace.iterdir())
    result = run([driver, verb, workspace, *args], env, expected=1, timeout=30)
    check(result.stdout == b"" and result.stderr == f"Mismatch {error} None Unchanged\n".encode("ascii"),
          f"{label}: expected {error} without publication or recovery, got {result.stderr!r}")
    check(set(workspace.iterdir()) == before, f"{label}: generation retained or published")


def receipt_controls(driver, env, workspace, box, receipt, icon, image):
    record_file = box / "build.record"
    original = receipt.data
    good_digest = digest(original)
    icon_digest = digest(icon.read_bytes())

    def stage_refusal(data, pin, error, label):
        record_file.write_bytes(data)
        refused(driver, env, workspace, "stage", [receipt.generation, pin, icon, icon_digest], error, label)

    def invalid(data, label):
        check(data != original, f"{label}: unchanged control")
        stage_refusal(data, good_digest, "Pin", label)
        stage_refusal(data, digest(data), "Record", label)

    other_mode, other_opt = (2, b"-o:speed") if receipt.mode == 1 else (1, b"-o:none")
    try:
        invalid(receipt.replace((receipt.mode_start, receipt.mode_start + 4), struct.pack(">I", other_mode)),
                "change record mode")
        invalid(receipt.replace((receipt.version_start, receipt.version_end),
                                text_field(receipt.version + b".other")), "change record version")
        legacy = original
        for (start, end), argv in reversed(list(zip(receipt.argv_spans, receipt.vectors))):
            legacy = legacy[:start] + argv_field(argv[:6] + argv[8:]) + legacy[end:]
        invalid(legacy, "complete 13/14/13 legacy receipt")
        for role, argv in enumerate(receipt.vectors):
            span = receipt.argv_spans[role]
            start = span[0]
            invalid(receipt.replace((start, start + 4), struct.pack(">I", len(argv) + 1)),
                    f"{ROLES[role]}: count only")
            for label, args in vector_mutations(argv, role, other_opt):
                invalid(receipt.replace(span, argv_field(args)), f"{ROLES[role]}: {label}")
        for role, leaf in enumerate(ROLES):
            product = box / leaf
            check(product.read_bytes() == image, f"{leaf}: fixture output differs")
            try:
                for label, forbidden in forbidden_images():
                    product.write_bytes(forbidden)
                    member = struct.pack(">Q", len(forbidden)) + hashlib.sha256(forbidden).digest()
                    data = receipt.replace(receipt.image_spans[role], member)
                    stage_refusal(data, digest(data), "Image", f"{leaf}: {label}")
            finally:
                product.write_bytes(image)
    finally:
        record_file.write_bytes(original)


def fixture_case(driver, env, parent, release, icon, observer):
    private = parent / ("Release fixture" if release else "Check fixture")
    source, toolchain, workspace = (private / name for name in ("source tree", "toolchain tree", "build workspace"))
    for directory in (source, toolchain, workspace):
        directory.mkdir(mode=0o700, parents=True)
    for directory in ("vendor/emaki", "vendor/hako/.raven", "vendor/odin-http-client/.raven/tls", "vendor/soko"):
        (source / directory).mkdir(mode=0o700, parents=True)
    (source / "vendor/hako/.raven/libhako_sqlite.a").write_bytes(b"fixture")
    (source / "VERSION").write_text(VERSION + "\n", encoding="ascii")
    for directory in ("base", "core", "sdk", "bin"):
        (toolchain / directory).mkdir(mode=0o700)
    compiler = toolchain / "odin"
    compiler.write_text(COMPILER, encoding="ascii")
    compiler.chmod(0o755)
    image = macho()
    inspect_image(image)
    fixture_image = source / "fixture.macho"
    fixture_image.write_bytes(image)

    def snapshot(path):
        return run([driver, "snapshot", path], env, timeout=30).stdout.decode("ascii").strip()

    source_pin, toolchain_pin = snapshot(source), snapshot(toolchain)
    verb = "build-release" if release else "build"
    args = [source, toolchain, REVISION, source_pin, toolchain_pin, VERSION, "1"]
    generation, pin = parse_pin(run([driver, verb, workspace, *args], env, timeout=30))
    box = workspace / f"build-{generation}"
    check(set(workspace.iterdir()) == {box}, f"{verb}: unexpected build generations")
    check({entry.name for entry in box.iterdir()} == {*ROLES, "build.record"}, f"{verb}: receipt and products")
    data = (box / "build.record").read_bytes()
    check(digest(data) == pin, f"{verb}: receipt digest")
    receipt = Receipt(data)
    check((receipt.generation, receipt.version, receipt.number, receipt.revision)
          == (generation, VERSION.encode("ascii"), 1, REVISION.encode("ascii")), f"{verb}: receipt identity")
    check((receipt.source, receipt.toolchain, receipt.mode) == (source_pin, toolchain_pin, 2 if release else 1),
          f"{verb}: receipt input pins and mode")
    for role, (entry, leaf) in enumerate(zip(ENTRIES, ROLES)):
        # The child sees the private pending generation, before its atomic rename.
        output = workspace / f".build-{generation}" / leaf
        expected = (
            os.fsencode(compiler), b"build", entry, b"-target:darwin_arm64", b"-minimum-os-version:14.0",
            b"-thread-count:1", NO_RPATH, NO_SOURCE_VERSION, b"-vet", b"-vet-nil-deref",
            b"-vet-uninitialized", b"-vet-atomic-access", VET[role], b"-o:speed" if release else b"-o:none",
            b"-out:" + os.fsencode(output),
        )
        if role == 1:
            expected += (b"-define:NOKO_VERSION=" + VERSION.encode("ascii"),)
        stem = f"argv.{leaf}"
        check((private / stem).read_bytes() == b"\0".join(expected) + b"\0", f"{verb} {leaf}: captured child argv")
        check(receipt.vectors[role] == expected, f"{verb} {leaf}: decoded receipt argv")
        check((private / f"{stem}.cwd").read_bytes() == os.fsencode(source) + b"\n", f"{verb} {leaf}: compiler cwd")
        start, end = receipt.image_spans[role]
        check(data[start:end] == struct.pack(">Q", len(image)) + hashlib.sha256(image).digest(),
              f"{verb} {leaf}: clean image length and digest")
    receipt_controls(driver, env, workspace, box, receipt, icon, image)
    controls = StageControls(driver, env, observer, workspace, box,
                             [generation, pin, icon, digest(icon.read_bytes())], private)
    static_controls(controls, receipt, image, forbidden_images()[0][1])
    fault_controls(controls, private, archive_case, image)

    for label, forbidden in forbidden_images():
        for capture in private.glob("argv.*"):
            capture.unlink()
        fixture_image.write_bytes(forbidden)
        args[3] = snapshot(source)
        refused(driver, env, workspace, verb, args, "Image", f"{verb}: {label}")
        check((private / "argv.noko-app").is_file(), f"{verb}: compiler did not produce the {label} fixture")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--consumer", type=Path, required=True)
    parser.add_argument("--run-dir", type=Path, required=True)
    args = parser.parse_args()
    driver = args.consumer.resolve(strict=True)
    run_dir = args.run_dir.resolve(strict=True)
    check(run_dir.stat().st_uid == os.geteuid() and run_dir.stat().st_mode & 0o777 == 0o700,
          "expected a private run directory")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=run_dir, prefix="desktop loader controls ") as child:
        private = Path(child)
        home = private / "home"
        home.mkdir(mode=0o700)
        env = {name: str(home) for name in (
            "HOME", "TMPDIR", "TMP", "TEMP", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
        )}
        env.update(PATH="", LC_ALL="C")
        assets = load_module("delivery_loader_icon", REPO / "packaging/desktop/make_stage_icon.py")
        icon = private / "NokoAppIcon.icns"
        icon.write_bytes(assets.make_icon())
        observer = build_observer(private, env)
        for release in (False, True):
            fixture_case(driver, env, private, release, icon, observer)
    print("Checked six native build vectors, receipt and loader refusals, and native stage preflight controls.")


if __name__ == "__main__":
    main()
