"""Real-binary acceptance of `package publish` over private local registries.

Usage: python -B cli.py DEBUG_NOKO SPEED_NOKO

Every repository, origin and package lives below a private directory of
RAVEN_RUN_DIR. Git reads only the synthetic identity written there.
"""
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

SHARED = Path(__file__).resolve().parent.parent / "local_package_contracts" / "cli.py"
SPEC = importlib.util.spec_from_file_location("package_contracts", SHARED)
contracts = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(contracts)
check, compact, write = contracts.check, contracts.compact, contracts.write
make_package, inventory = contracts.make_package, contracts.inventory

ROUTES = (("package",), ("workflow", "package"))
CONFIG = Path(".noko/workflow-packages/registries.json")
REMOTE = "https://github.com/owner/published"
PUBLISHED = ["packages/sample/noko-package.json", "packages/sample/tool.sh",
             "packages/sample/workflow.json", "registry-index.json", "registry/sample.json"]


class World:
    def __init__(self, binary, root):
        self.root = root
        home = root / "home"
        write(home / ".gitconfig", "[user]\n\tname = Synthetic\n\temail = synthetic@example.invalid\n")
        self.cli = contracts.Runner(binary, home)
        self.source = root / "source"
        self.digest = make_package(self.source, "sample", extra=[("tool.sh", 1, b"#!/bin/sh\n")])[0]
        for folder in (".git", ".hg", ".svn"):
            write(self.source / folder / "private", b"metadata")

    def run(self, route, *args):
        done = subprocess.run(
            [self.cli.binary, *route, "publish", *args], cwd=self.root, env=self.cli.environment(),
            stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
        return done.returncode, done.stdout.decode(), done.stderr.decode()

    def git(self, repository, *args):
        env = dict(self.cli.environment(), GIT_CONFIG_NOSYSTEM="1")
        done = subprocess.run(["/usr/bin/git", "-C", str(repository), *args], env=env,
                              capture_output=True, check=True, timeout=60)
        return done.stdout.decode().strip()

    def record(self, registry_id="local"):
        return ('{"packageName":"sample","registryId":"%s","sourcePath":"packages/sample",'
                '"checksum":"%s"}\n' % (registry_id, self.digest))

    def succeeds(self, route, *args, registry_id="local"):
        got = self.run(route, *args)
        check(got == (0, self.record(registry_id), ""), f"{args}: {got}")

    def refused(self, message, *args, code=1):
        before = inventory(self.source)
        for route in ROUTES:
            got = self.run(route, *args)
            check(got == (code, "", f"package: {message}\n"), f"{args}: {got}")
        check(inventory(self.source) == before, f"{args}: source untouched")

    def repository(self, name, origin=None):
        repository = self.root / name
        repository.mkdir(mode=0o755)
        self.git(repository, "init", "-q", "-b", "main")
        write(repository / "README", b"registry\n")
        self.git(repository, "add", "-A")
        self.git(repository, "commit", "-q", "-m", "Start")
        if origin is not None:
            self.git(repository, "remote", "add", "origin", origin)
        return repository


def files(root):
    """Content and mode of everything outside the Git directory."""
    out = {}
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root)
        if relative.parts[0] == ".git":
            continue
        info = path.lstat()
        content = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else ""
        out[str(relative)] = (info.st_mode, content)
    return out


def published(world, registry, registry_id="local"):
    found = sorted(k for k, v in files(registry).items() if v[1] and k != "README")
    check(found == PUBLISHED, f"published files {found}")
    record = json.loads((registry / "registry/sample.json").read_text())
    check(record == json.loads(world.record(registry_id)), f"stored record {record}")
    index = json.loads((registry / "registry-index.json").read_text())
    check(index["registry"]["id"] == registry_id, "index registry identity")
    check([(p["name"], p["directory"]) for p in index["packages"]] == [("sample", "packages/sample")],
          "index lists the published package")
    check((registry / "packages/sample/tool.sh").stat().st_mode & 0o111 != 0, "executable bit kept")


def admission(world):
    registry = world.repository("untouched")
    before = inventory(registry)
    path = ("--registry-local-path", "untouched")
    world.refused("publication requires --dry-run, --yes or --force", "source", *path)
    world.refused("--pr-base requires --create-pr", "source", *path, "--yes", "--pr-base", "release")
    world.refused("live pull request creation is deferred", "source", *path, "--yes", "--create-pr")
    world.refused("package ID does not match the manifest", "source", *path, "--yes", "--package-id", "other")
    world.refused("invalid publication branch", "source", *path, "--yes", "--branch", "a..b")
    world.refused("registry has no local path; use --registry-local-path or configure localPath",
                  "source", "--yes")
    world.refused("expected one package argument", "--yes")
    world.refused("option --dry-run takes no value", "source", "--dry-run=true", code=2)
    world.refused("duplicate package option", "source", "--yes", "--yes", code=2)
    world.refused("unknown option --output", "source", "--output", "json", code=2)
    world.refused("missing value for --branch", "source", "--branch", code=2)
    for route in ROUTES:
        world.succeeds(route, "source", *path, "--dry-run")
        world.succeeds(route, "source", *path, "--dry-run", "--create-pr", "--pr-base", "release")
        world.succeeds(route, "source", *path, "--dry-run", "--package-id", "sample")
    broken = world.root / "broken"
    shutil.copytree(world.source, broken)
    write(broken / "tool.sh", b"changed\n", 0o755)
    world.refused("package digest mismatch", "broken", *path, "--yes")
    check(inventory(registry) == before, "refusals and dry runs write nothing")


def direct(world):
    plain = world.root / "plain"
    plain.mkdir(mode=0o755)
    world.succeeds(ROUTES[0], "source", "--registry-local-path", "plain", "--yes")
    published(world, plain)
    stored = inventory(plain)
    world.refused("package already exists in the registry",
                  "source", "--registry-local-path", "plain", "--yes")
    check(inventory(plain) == stored, "a collision changes nothing")

    for number, route in enumerate(ROUTES):
        origin = world.root / f"origin{number}.git"
        origin.mkdir()
        world.git(origin, "init", "-q", "--bare", "-b", "main")
        registry = world.repository(f"direct{number}", f"file://{origin}")
        world.succeeds(route, "source", "--registry-local-path", registry.name, "--yes")
        published(world, registry)
        check(world.git(registry, "status", "--porcelain") == "", "clean after publication")
        check(world.git(registry, "log", "-1", "--format=%s") == "Publish sample", "commit subject")
        head = world.git(registry, "rev-parse", "HEAD")
        check(world.git(origin, "rev-parse", "refs/heads/main") == head, "local origin received the commit")

    registry = world.repository("remote", REMOTE)
    world.succeeds(ROUTES[0], "source", "--registry-local-path", "remote", "--yes", "--branch", "feature/pub")
    published(world, registry)
    check(world.git(registry, "symbolic-ref", "--short", "HEAD") == "feature/pub", "publication branch")
    check(world.git(registry, "log", "-1", "--format=%s") == "Publish sample", "committed locally")
    check(world.git(registry, "show-ref", "--hash", "refs/heads/main") !=
          world.git(registry, "rev-parse", "HEAD"), "main is unchanged")


def configured(world):
    write(world.root / CONFIG, compact({"registries": [
        {"id": "team", "url": REMOTE, "defaultBranch": "main", "localPath": "team"}]}))
    registry = world.repository("team")
    world.succeeds(ROUTES[1], "source", "--registry", "team", "--yes", registry_id="team")
    published(world, registry, "team")


def unchanged_after_failure(world):
    """Dirty checkouts and failures after the first write leave no trace."""
    dirty = world.repository("dirty")
    write(dirty / "stray", b"uncommitted")
    before = files(dirty)
    world.refused("registry checkout has uncommitted changes",
                  "source", "--registry-local-path", "dirty", "--yes", "--branch", "other")
    check(files(dirty) == before, "dirty checkout is untouched")
    check(world.git(dirty, "branch", "--list", "other") == "", "no branch created")

    invalid = world.repository("invalid")
    write(invalid / "packages/old/noko-package.json", b"{")
    world.git(invalid, "add", "-A")
    world.git(invalid, "commit", "-q", "-m", "Invalid package")
    unsigned = world.repository("unsigned")
    world.git(unsigned, "config", "user.name", "")
    for registry in (invalid, unsigned):
        before, head = files(registry), world.git(registry, "rev-parse", "HEAD")
        code, out, err = world.run(ROUTES[0], "source", "--registry-local-path", registry.name,
                                   "--yes", "--branch", "attempt")
        expected = ("package: cannot commit the publication\n" if registry == unsigned
                    else "package: invalid package packages/old: ")
        check(code == 1 and out == "" and err.startswith(expected), f"{registry.name}: {code} {err!r}")
        check(files(registry) == before, f"{registry.name}: files restored")
        check(world.git(registry, "rev-parse", "HEAD") == head, f"{registry.name}: history unchanged")
        check(world.git(registry, "status", "--porcelain") == "", f"{registry.name}: clean")
        check(world.git(registry, "symbolic-ref", "--short", "HEAD") == "main", "branch restored")
        check(world.git(registry, "branch", "--list", "attempt") == "", "new branch removed")

    plain = world.root / "unindexable"
    plain.mkdir(mode=0o755)
    write(plain / "packages/old/noko-package.json", b"{")
    write(plain / "registry-index.json", b"prior\n")
    before = files(plain)
    code, out, err = world.run(ROUTES[1], "source", "--registry-local-path", plain.name, "--yes")
    check(code == 1 and out == "" and err.startswith("package: invalid package packages/old: "),
          f"plain failure: {code} {err!r}")
    check(files(plain) == before, "plain registry restored after a late failure")


def refused_targets(world):
    """A busy, overlapping or unreadable request writes nothing."""
    busy = world.repository("busy")
    before = inventory(busy)
    holder = os.open(busy, os.O_RDONLY)
    try:
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        world.refused("registry is busy", "source", "--registry-local-path", "busy", "--yes")
    finally:
        os.close(holder)
    check(inventory(busy) == before, "a busy registry is untouched")

    world.root.chmod(0o755)
    before = inventory(world.root)
    world.refused("the registry and the package source overlap",
                  "source", "--registry-local-path", ".", "--yes")
    check(inventory(world.root) == before, "an overlapping registry is untouched")

    shutil.copytree(world.source, world.root / "unreadable")
    write(world.root / "unreadable/noko-package.json", b"{")
    before = inventory(busy)
    for route in ROUTES:
        code, out, err = world.run(route, "unreadable", "--registry-local-path", "busy", "--yes")
        check(code == 1 and out == "" and err.startswith("package: "), f"bad manifest: {code} {err!r}")
    check(inventory(busy) == before, "a corrupted manifest writes nothing")


def failed_push(world):
    """The local commit stays and the failed push is reported."""
    registry = world.repository("unpushed", f"file://{world.root / 'missing.git'}")
    got = world.run(ROUTES[0], "source", "--registry-local-path", registry.name, "--yes")
    check(got == (1, "", "package: committed locally, but the push failed\n"), f"failed push: {got}")
    published(world, registry)
    check(world.git(registry, "log", "-1", "--format=%s") == "Publish sample", "commit kept")
    check(world.git(registry, "status", "--porcelain") == "", "clean after a failed push")


def main():
    if len(sys.argv) not in (2, 3) or not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("usage: cli.py DEBUG SPEED through .raven/raven builds run")
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
    for binary in (str(Path(p).resolve()) for p in sys.argv[1:]):
        root = Path(tempfile.mkdtemp(prefix="pkg-publish.", dir=run_dir)).resolve()
        try:
            for name, scenario in (("admission", admission), ("direct", direct),
                                   ("configured", configured), ("failure", unchanged_after_failure),
                                   ("targets", refused_targets), ("push", failed_push)):
                (root / name).mkdir()
                scenario(World(binary, root / name))
        finally:
            shutil.rmtree(root)
    print(f"package publication checks passed: {contracts.CHECKS}")


if __name__ == "__main__":
    main()
