"""Offline protocol, guest parser and pinned-platform link checks."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PLATFORM = ROOT / "platform" / "media-apple"
OFFLINE = ["sandbox-exec", "-p", "(version 1) (allow default) (deny network*)"]
sys.path.insert(0, str(ROOT / "scripts"))
import odin_paths


def run(argv, env, log):
    print(*argv, file=log, flush=True)
    status = subprocess.run(argv, env=env, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT).returncode
    print(f"exit {status}", file=log, flush=True)
    return status


def helper_link(output, scratch, env, log):
    source = Path(os.environ.get("NOKO_MEDIA_SWIFTPM_REPOSITORIES") or ROOT / ".raven/media-swiftpm-repositories")
    if not source.is_dir():
        print(f"Open helper link gate: no provisioned offline SwiftPM repository directory at {source}.", file=log)
        return 1
    project = scratch / "media-apple"
    shutil.copytree(PLATFORM, project)
    cache = scratch / "swiftpm"
    cache.mkdir()
    shutil.copytree(source, cache / "repositories")
    # SwiftPM must not access a registry or a remote Git URL, even if a
    # repository or revision is missing from the provisioned cache.
    # SwiftPM's manifest sandbox cannot be nested inside this sandbox.
    # The outer sandbox still covers SwiftPM, Git and all compiler children.
    swiftscratch = scratch / "build"
    argv = ["swift", "build", "--configuration", "debug", "--package-path", project,
            "--scratch-path", swiftscratch, "--cache-path", cache, "--jobs", "3", "--disable-sandbox",
            "--force-resolved-versions"]
    pinned = project / "Package.resolved"
    before = json.loads(pinned.read_text())
    status = run([*OFFLINE, *argv, "--product", "noko-media-apple"], env, log)
    if status:
        return status
    after = json.loads(pinned.read_text())
    expected = {row["identity"]: row["state"] for row in before["pins"]}
    actual = {row["identity"]: row["state"] for row in after["pins"]}
    if expected["containerization"]["revision"] != "a483ade31353f8c61f7ce68582cc51a0f1b06c5b" or any(
        expected.get(name) != value for name, value in actual.items()
    ) or actual.get("containerization") != expected["containerization"]:
        print("Unexpected SwiftPM revision or pin after local resolution.", file=log)
        return 1
    locate = [*OFFLINE, *argv, "--show-bin-path"]
    print(*locate, file=log, flush=True)
    location = subprocess.run(locate, env=env, cwd=ROOT, stdout=subprocess.PIPE, stderr=log, text=True)
    print(location.stdout, end="", file=log)
    print(f"exit {location.returncode}", file=log, flush=True)
    if location.returncode:
        return location.returncode
    products = Path(location.stdout.strip()).resolve()
    if not products.is_relative_to(swiftscratch.resolve()):
        print(f"SwiftPM product directory escaped build scratch: {products}", file=log)
        return 1
    helper = products / "noko-media-apple"
    if not helper.is_file():
        print(f"Missing linked product {helper}", file=log)
        return 1
    binary = output / "noko-media-apple"
    shutil.copy2(helper, binary)
    sign = run([*OFFLINE, "codesign", "--force", "--sign", "-", "--options", "runtime",
                "--entitlements", PLATFORM / "entitlements.plist", binary], env, log)
    return sign or run([*OFFLINE, "codesign", "--verify", "--strict", binary], env, log)


def guest_link(output, scratch, env, log):
    sysroot = os.environ.get("NOKO_MEDIA_LINUX_SYSROOT")
    binary = output / "noko-media-measure"
    if sysroot:
        if not Path(sysroot).is_dir():
            print(f"Open guest link gate: configured Linux sysroot is unavailable at {sysroot}.", file=log)
            return 1
        compiler = ["clang", "--target=aarch64-linux-gnu", f"--sysroot={sysroot}", "-fuse-ld=lld"]
    else:
        zig = shutil.which("zig") or "/opt/homebrew/bin/zig"
        if not os.access(zig, os.X_OK):
            print("Open guest link gate: Zig is unavailable and no Linux sysroot was configured.", file=log)
            return 1
        compiler = [zig, "cc", "-target", "aarch64-linux-musl"]
        env = dict(env, ZIG_GLOBAL_CACHE_DIR=str(scratch / "zig-global"), ZIG_LOCAL_CACHE_DIR=str(scratch / "zig-local"))
    result = run([*OFFLINE, *compiler, "-O0", "-static", "-std=c17", "-Wall", "-Wextra", "-Werror",
                  PLATFORM / "guest" / "measure.c", "-o", binary], env, log)
    if result:
        return result
    with binary.open("rb") as linked:
        header = linked.read(20)
    if header[:6] != b"\x7fELF\x02\x01" or header[18:20] != b"\xb7\x00":
        print("Guest measurement product is not an arm64 Linux ELF binary.", file=log)
        return 1
    return run(["file", binary], env, log)


def main(output, portable_only=False):
    output = Path(output).absolute()
    output.mkdir(exist_ok=True, parents=True)
    root = odin_paths.build_dir(ROOT)
    path = output / "apple-helper.log"
    with tempfile.TemporaryDirectory(prefix="run.", dir=root) as name, path.open("w") as log:
        scratch = Path(name)
        home = scratch / "home"
        home.mkdir(mode=0o700)
        env = dict(os.environ, HOME=str(home), TMPDIR=name, TMP=name, TEMP=name,
                   CLANG_MODULE_CACHE_PATH=str(scratch / "clang"), SWIFTPM_MODULECACHE_OVERRIDE=str(scratch / "module"),
                   GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null", GIT_TERMINAL_PROMPT="0",
                   GIT_NO_LAZY_FETCH="1")
        protocol_test = output / "apple-protocol-test"
        host_probe = output / "apple-measure-test"
        results = []
        for args in (
            ["swiftc", "-Onone", "-warnings-as-errors", "-module-cache-path", scratch / "swift",
             PLATFORM / "Sources" / "MediaApple" / "Protocol.swift",
             PLATFORM / "tests" / "ProtocolTest.swift", "-o", protocol_test],
            ["cc", "-std=c17", "-O0", "-Wall", "-Wextra", "-Werror",
             PLATFORM / "guest" / "measure_test.c", "-o", host_probe],
        ):
            built = run(args, env, log)
            results.append(built or run([args[-1]], env, log))
        if not portable_only:
            results.extend([helper_link(output, scratch, env, log), guest_link(output, scratch, env, log)])
        status = int(any(results))
        print(f"overall exit {status}", file=log)
    print(f"{path} exit {status}", flush=True)
    return status


if __name__ == "__main__":
    args = sys.argv[1:]
    raise SystemExit(main(args[0], portable_only=args[1:] == ["--portable-only"]))
