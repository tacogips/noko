"""Real-binary acceptance of `registry remove`, archive `validate` and the
`noko package` and `noko workflow package` routes.

Usage: python -B cli.py DEBUG_NOKO SPEED_NOKO

Every file lives below a private directory of RAVEN_RUN_DIR.
"""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import zipfile

SHARED = Path(__file__).resolve().parent.parent / "local_package_contracts" / "cli.py"
SPEC = importlib.util.spec_from_file_location("package_contracts", SHARED)
contracts = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(contracts)
check, compact, write = contracts.check, contracts.compact, contracts.write
make_package, inventory = contracts.make_package, contracts.inventory

ROUTES = (("package",), ("workflow", "package"))
UNAVAILABLE = ()
# Refusals of the package store verbs that need no installed package.
STORE_REFUSALS = (
    (("install", "absent"), 1, "package not found in offline registry: absent"),
    (("install", "https://github.com/owner/repo"), 1, "remote package sources are not available offline"),
    (("install",), 2, "expected one package source"),
    (("ci",), 1, "missing lockfile"),
    (("update", "absent"), 1, "package absent is not installed"),
    (("remove", "absent"), 1, "package absent is not installed"),
    (("checkout", "absent"), 1, "package absent is not installed"),
    (("run", "absent"), 1, "package absent is not installed"),
    (("temp-run",), 2, "expected one package argument"),
    (("sync", "--scope", "global"), 1, "scope must be user, project, or all"),
)
URL = "https://github.com/owner/repo"
CONFIG = Path(".noko/workflow-packages/registries.json")


def routed(cli, work, route, args, code, out="", err=""):
    """One process through the given spelling, with exact streams."""
    done = contracts.subprocess.run(
        [cli.binary, *route, *args], cwd=work, env=cli.environment(), stdin=contracts.subprocess.DEVNULL,
        capture_output=True, timeout=60)
    actual = (done.returncode, done.stdout.decode(), done.stderr.decode())
    check(actual == (code, out, err), f"{route} {args}: {actual}")


def unavailable(cli, work):
    before = inventory(work)
    for route in ROUTES:
        for verb in UNAVAILABLE:
            routed(cli, work, route, (verb, "anything"), 1,
                   err=f"package: unsupported package operation: {verb}\n")
    check(inventory(work) == before, "unavailable verbs write nothing")


def store_verbs(cli, work):
    """Both routes reach the store verbs. Their lifecycle is checked by
    tests/package_store; here are one success and the exact refusals."""
    before = inventory(work)
    for route in ROUTES:
        for args, code, message in STORE_REFUSALS:
            routed(cli, work, route, args, code, err=f"package: {message}\n")
        routed(cli, work, route, ("sync",), 0, out="no package stores found to sync\n")
    check(inventory(work) == before, "refused store verbs write nothing")
    for route in ROUTES:
        project = work / "-".join(route)
        project.mkdir()
        digest, _ = make_package(project / "source", "sample")
        routed(cli, project, route, ("install", "source"), 0, out=f"installed sample 1.0.0 {digest}\n")
        routed(cli, project, route, ("list",), 0, out="sample\t1.0.0\n")
        routed(cli, project, route, ("remove", "sample"), 0, out=f"removed sample 1.0.0 {digest}\n")
        routed(cli, project, route, ("list",), 0, out="no packages found\n")


def publication(cli, work):
    """Both routes publish into a plain local registry and refuse without one."""
    digest, _ = make_package(work / "source", "sample")
    record = compact_record(digest)
    for route in ROUTES:
        registry = work / "-".join(route)
        registry.mkdir(mode=0o755)
        args = ("publish", "source", "--registry-local-path", registry.name)
        before = inventory(work)
        routed(cli, work, route, args, 1,
               err="package: publication requires --dry-run, --yes or --force\n")
        routed(cli, work, route, (*args, "--create-pr", "--yes"), 1,
               err="package: live pull request creation is deferred\n")
        routed(cli, work, route, (*args, "--dry-run"), 0, out=record)
        check(inventory(work) == before, "refusals and dry runs write nothing")
        routed(cli, work, route, (*args, "--yes"), 0, out=record)
        check((registry / "packages/sample/workflow.json").is_file(), "package published")
        check(json.loads((registry / "registry/sample.json").read_text()) == json.loads(record),
              "publication record stored")
        stored = inventory(registry)
        routed(cli, work, route, (*args, "--yes"), 1,
               err="package: package already exists in the registry\n")
        check(inventory(registry) == stored, "a second publication changes nothing")


def compact_record(digest):
    return ('{"packageName":"sample","registryId":"local","sourcePath":"packages/sample",'
            f'"checksum":"{digest}"}}\n')


def rows(base):
    return [r["id"] for r in json.loads((base / CONFIG).read_text())["registries"]]


def removal(cli, work):
    sentinel = work / "registries-root" / "keep.txt"
    write(sentinel, b"outside")
    for route in ROUTES:
        base = work / "-".join(route)
        base.mkdir()
        missing = "package: registry not found: two\n"
        routed(cli, base, route, ("registry", "remove", "two"), 1, err=missing)
        check(inventory(base) == [], "absent entry creates nothing")
        for name in ("one", "two", "three"):
            routed(cli, base, route, ("registry", "add", name, f"{URL}-{name}"), 0)
        saved = (base / CONFIG).read_bytes()
        routed(cli, base, route, ("registry", "remove", "two", "--check"), 0)
        routed(cli, base, route, ("registry", "remove", "two", "--registry-url", URL), 1, err=missing)
        routed(cli, base, route, ("registry", "remove"), 1, err="package: expected registry ID\n")
        routed(cli, base, route, ("registry", "remove", "two", "three"), 1,
               err="package: unexpected package argument\n")
        routed(cli, base, route, ("registry", "remove", "two", "--output", "json"), 2,
               err="package: unknown option --output\n")
        check((base / CONFIG).read_bytes() == saved, "checks and refusals keep the bytes")
        routed(cli, base, route, ("registry", "remove", "two", "--registry-url", f"{URL}-two"), 0)
        check(rows(base) == ["one", "three"], "order of retained rows")
        check((base / CONFIG).stat().st_mode & 0o777 == 0o600, "removal keeps the config private")
        routed(cli, base, route, ("registry", "remove", "two"), 1, err=missing)
        # --registry wins over the positional ID.
        routed(cli, work, route, ("registry", "remove", "three", "--registry", "one",
                                  "--destination", base.name), 0)
        check(rows(base) == ["three"], "selected by option")
        routed(cli, base, route, ("registry", "remove", "three"), 0)
        check((base / CONFIG).read_text() == json.dumps({"registries": []}, indent=2), "last row removed")
    check(sentinel.read_bytes() == b"outside", "registry roots are never deleted")


def refused_config(cli, work):
    """Removal refuses an untrusted config without changing anything."""
    row = {"id": "one", "url": URL, "defaultBranch": "main"}
    outside = work / "outside.json"
    write(outside, compact({"registries": [row]}))
    for name, content, message in (
            ("truncated", "{", "invalid registry config"),
            ("untyped", compact({"registries": "one"}), "invalid registry config"),
            ("duplicate", compact({"registries": [row, row]}), "duplicate registry ID"),
            ("linked", None, "unreadable registry config")):
        base = work / name
        if content is None:
            (base / CONFIG).parent.mkdir(parents=True)
            (base / CONFIG).symlink_to(outside)
        else:
            write(base / CONFIG, content)
        before = inventory(work)
        for route in ROUTES:
            for extra in ((), ("--check",)):
                routed(cli, base, route, ("registry", "remove", "one", *extra), 1,
                       err=f"package: {message}\n")
        check(inventory(work) == before, f"{name} config is left unchanged")


def legacy(cli, work):
    base = work / "legacy"
    old = base / ".riela" / "workflow-packages" / "registries.json"
    write(old, compact({"registries": [{"id": "old", "url": URL, "defaultBranch": "main"}]}))
    saved = old.read_bytes()
    cli.ok(base, "registry", "remove", "old", out="")
    cli.ok(base, "registry", "list", out="")
    check(old.read_bytes() == saved, "legacy config is not rewritten")


def archives(cli, work, stages):
    authored = work / "authored"
    digest, _ = make_package(authored, "sample", extra=[("tool.sh", 1, b"#!/bin/sh\n"), ("data/a.txt", 0, b"a")])
    cli.ok(work, "pack", "authored", out="")
    text = f"sample 1.0.0 {digest}\n"
    value = compact({"digest": digest, "name": "sample", "version": "1.0.0"}) + "\n"
    before = inventory(work)
    for route in ROUTES:
        routed(cli, work, route, ("validate", "authored.nokopkg"), 0, out=text)
        routed(cli, work, route, ("validate", "authored.nokopkg", "--output", "json"), 0, out=value)
    check(inventory(work) == before, "validation changes nothing beside the archive")

    def refused(name, message):
        cli.fails(work, message, "validate", name)

    (work / "linked.nokopkg").symlink_to("authored.nokopkg")
    refused("linked.nokopkg", "cannot open package directory")
    write(work / "junk.nokopkg", b"not a zip")
    refused("junk.nokopkg", "invalid package archive")
    good = (work / "authored.nokopkg").read_bytes()
    write(work / "short.nokopkg", good[:-1])
    refused("short.nokopkg", "invalid package archive")
    with zipfile.ZipFile(work / "authored.nokopkg") as z:
        entry = z.getinfo("data/a.txt")
    damaged = bytearray(good)
    start = entry.header_offset + 30 + len(entry.filename)
    damaged[start] ^= 0xFF
    write(work / "damaged.nokopkg", bytes(damaged))
    refused("damaged.nokopkg", "invalid package archive")
    left = sorted(p.name for p in stages.glob("noko-validate.*"))
    check(left == [], f"staging is removed on every path {left}")


def main():
    if len(sys.argv) not in (2, 3) or not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("usage: cli.py DEBUG SPEED through .raven/raven builds run")
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
    for binary in (str(Path(p).resolve()) for p in sys.argv[1:]):
        root = Path(tempfile.mkdtemp(prefix="pkg-lifecycle.", dir=run_dir)).resolve()
        try:
            for name in ("home", "verbs", "store", "store-home", "publication", "removal", "refused", "archives"):
                (root / name).mkdir(parents=True)
            cli = contracts.Runner(binary, root / "home")
            unavailable(cli, root / "verbs")
            # The database lives below HOME, so these verbs get their own.
            store_verbs(contracts.Runner(binary, root / "store-home"), root / "store")
            publication(cli, root / "publication")
            removal(cli, root / "removal")
            legacy(cli, root / "removal")
            refused_config(cli, root / "refused")
            # The runner points TMPDIR at its private home.
            archives(cli, root / "archives", root / "home")
        finally:
            shutil.rmtree(root)
    print(f"local package lifecycle checks passed: {contracts.CHECKS}")


if __name__ == "__main__":
    main()
