"""Real-binary acceptance of `noko workflow manifest validate`.

Usage: python -B cli.py DEBUG_NOKO SPEED_NOKO

Every file lives below a private directory of RAVEN_RUN_DIR. HOME and XDG
point there too. Only that directory is removed.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

BINARIES = [str(Path(p).resolve()) for p in sys.argv[1:3]]
assert len(BINARIES) in (1, 2)
ROOT = Path(tempfile.mkdtemp(prefix="manifest.", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
WORK = ROOT / "work"
CHECKS = 0

HEX = "a" * 64
CURRENT = {"name": "@owner/example", "version": "1.2.3",
           "integrity": {"algorithm": "sha256", "format": "noko-pkg-sha256-v1", "digest": "sha256:" + HEX}}
PIN = {"name": "native", "version": "1", "executionKind": "native-bundle"}
NATIVE = dict(CURRENT, dependencies=[{"packageId": "dep", "plugins": [PIN]}])
DECLARATIVE = dict(CURRENT, dependencies=[{"packageId": "dep", "plugins": [dict(PIN, executionKind="declarative")]}])
LEGACY_NATIVE = (
    '{"name":"legacy","version":"1.0.0","kind":"node-addon","checksum":"900150983cd24fb0d6963f7d28e17f72",'
    '"checksumAlgorithm":"md5","addons":[{"name":"example","version":"1","sourcePath":"bin/example.bundle",'
    '"execution":{"kind":"native-bundle","abiVersion":1,"bundleIdentifier":"example.bundle",'
    '"codeSignatureRequirement":"identifier example.bundle"}}]}')
D20 = "D20: legacy native-bundle execution is unsupported; migrate to noko-plugin.toml"
REMOVED = " has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands"


def check(condition, label):
    global CHECKS
    CHECKS += 1
    if not condition:
        sys.exit(f"FAIL: {label}")


def write(relative, content):
    path = WORK / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content if isinstance(content, str) else json.dumps(content))


def snapshot():
    out = []
    for path in sorted(ROOT.rglob("*")):
        info = path.lstat()
        body = path.read_bytes() if path.is_file() else b""
        out.append((str(path.relative_to(ROOT)), info.st_mode, info.st_mtime_ns, body))
    return out


def run(binary, args, cwd):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(ROOT / "home"), "XDG_CONFIG_HOME": str(ROOT / "home/config"),
           "XDG_DATA_HOME": str(ROOT / "home/data"), "XDG_STATE_HOME": str(ROOT / "home/state"),
           "TMPDIR": str(ROOT / "tmp")}
    return subprocess.run([binary, *args], cwd=cwd, env=env, capture_output=True, timeout=30,
                          stdin=subprocess.DEVNULL)


def expect(tail, code, out="", err="", cwd=None):
    cwd = cwd or WORK
    before = snapshot()
    for binary in BINARIES:
        done = run(binary, ["workflow", "manifest", "validate", *tail], cwd)
        got = (done.returncode, done.stdout.decode(), done.stderr.decode())
        wanted = (code, out, err + "\n" if err else "")
        check(got == wanted, f"{tail}: wanted {wanted} got {got}")
    check(snapshot() == before, f"{tail}: files changed")


def ok(tail, **more):
    expect(tail, 0, "manifest is valid\n", **more)


def refused(tail, err, **more):
    expect(tail, 1, err=err, **more)


def usage(tail, err):
    expect(tail, 2, err=err)


def main():
    for name in ("work", "home", "tmp", "elsewhere"):
        (ROOT / name).mkdir()
    write("current.json", CURRENT)
    write("native.json", NATIVE)
    write("declarative.json", DECLARATIVE)
    write("native/riela-package.json", NATIVE)
    write("addon/riela-package.json", LEGACY_NATIVE)
    write("addon/other.json", LEGACY_NATIVE)
    write("legacy/riela-package.json", '{"name":"legacy"}')
    write("legacy/noko-package.json", '{"name":"legacy"}')
    write("legacy/x-riela-package.json", '{"name":"legacy"}')
    write("legacy/riela-package.json.bak", '{"name":"legacy"}')
    write("legacy/anything", '{"name":"legacy"}')
    write("case/Riela-package.json", '{"name":"legacy"}')

    # The reference fixture, both output modes and the execution switch.
    for tail in (["current.json"], ["current.json", "--executable"], ["--executable", "current.json"],
                 ["current.json", "--output", "text"], ["declarative.json", "--executable"],
                 [str(WORK / "current.json")]):
        ok(tail)
    for tail in (["current.json", "--output", "json"], ["--output", "json", "--executable", "current.json"],
                 ["--output", "text", "current.json", "--output", "json"]):
        expect(tail, 0, '{"valid":true}\n')
    ok(["current.json", "--output", "json", "--output", "text", "--executable", "--executable"])

    # Native entries by source and switch.
    for extra in ([], ["--executable"], ["--output", "json"]):
        refused(["native.json", *extra], D20)
    ok(["native/riela-package.json"])
    refused(["native/riela-package.json", "--executable"], D20)
    expect(["--executable", "--output", "json", "native/riela-package.json"], 1, err=D20)
    ok(["addon/riela-package.json"])
    refused(["addon/riela-package.json", "--executable"], D20)
    refused(["addon/other.json"], "INVALID_MANIFEST: missing integrity")

    # Only the exact basename selects the legacy source.
    ok(["legacy/riela-package.json", "--executable"])
    for name in ("legacy/noko-package.json", "legacy/x-riela-package.json", "legacy/riela-package.json.bak",
                 "legacy/anything", "case/Riela-package.json"):
        refused([name], "INVALID_MANIFEST: missing package version")

    # Representative decode refusals through the binary.
    write("bad/syntax.json", "{")
    write("bad/duplicate.json", '{"name":"a","name":"b"}')
    write("bad/unknown.json", dict(CURRENT, unexpected=True))
    write("bad/algorithm.json", {"name": 7, "integrity": None})
    write("bad/name.json", dict(CURRENT, name="../outside"))
    write("bad/path.json", dict(CURRENT, workflowDirectory="../escape"))
    write("bad/self.json", dict(CURRENT, dependencies=["@owner/example"]))
    write("bad/type.json", dict(CURRENT, tags="x"))
    for name, reason in (("syntax", "malformed JSON"), ("duplicate", "malformed JSON"),
                         ("unknown", 'unsupported key "unexpected" at /'),
                         ("algorithm", "missing integrity algorithm"), ("name", "invalid package name"),
                         ("path", "unsafe package-relative path"), ("self", "invalid dependency package ID"),
                         ("type", "unsupported or malformed field")):
        refused([f"bad/{name}.json", "--output", "json"], "INVALID_MANIFEST: " + reason)

    # File errors and relative or absolute working directories.
    missing = "No such file or directory (os error 2)"
    directory = "Is a directory (os error 21)"
    refused(["missing.json"], missing)
    refused(["legacy"], directory)
    refused([""], directory)
    refused(["current.json/below"], "Not a directory (os error 20)")
    refused(["current.json", "--working-dir", "nowhere"], missing)
    other = ROOT / "elsewhere"
    refused(["current.json"], missing, cwd=other)
    ok(["current.json", "--working-dir", "../work"], cwd=other)
    ok(["current.json", "--working-dir", str(WORK)], cwd=other)
    ok(["riela-package.json", "--working-dir", "nowhere", "--working-dir", "legacy"])
    ok([str(WORK / "current.json"), "--working-dir", "nowhere"])

    # Usage is decided before any file access.
    usage([], "missing manifest path")
    usage(["--executable"], "missing manifest path")
    for tail in (["a", "b"], ["-h"], ["--"], ["--output=json", "current.json"], ["current.json", "--executable=1"],
                 ["missing.json", "extra"], ["current.json", "extra", "--bogus"]):
        usage(tail, "invalid manifest arguments")
    for value in ("yaml", "table", ""):
        usage(["missing.json", "--output", value], "invalid output format")
    usage(["current.json", "--output"], "missing value for --output")
    usage(["current.json", "--working-dir"], "missing value for --working-dir")
    usage(["current.json", "--working-dir", "--executable"], "value for --working-dir must not start with '-'")
    usage(["--bogus", "a", "b"], "unsupported option --bogus")
    for flag in ("--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable"):
        usage(["current.json", flag, "x"], flag + REMOVED)

    # Neighbouring commands keep their own routes.
    for binary in BINARIES:
        for args in (["workflow", "manifest"], ["workflow", "manifest", "validatex", "current.json"]):
            done = run(binary, args, WORK)
            check(done.returncode != 0 and b"manifest is valid" not in done.stdout
                  and b"missing manifest path" not in done.stderr, f"{args} reached the manifest route")
        done = run(binary, ["package", "validate"], WORK)
        check((done.returncode, done.stderr) == (1, b"package: expected one package argument\n"),
              "package validate changed")


try:
    main()
finally:
    shutil.rmtree(ROOT)
print(f"workflow manifest validate: {CHECKS} binary checks passed")
