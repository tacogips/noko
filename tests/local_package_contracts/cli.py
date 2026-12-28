"""Real-binary acceptance of `noko package init|validate|list|status`.

Usage: python -B cli.py DEBUG_NOKO SPEED_NOKO FAULT_NOKO

Fixtures and the digest, receipt and fingerprint encoders here are independent
of the implementation. Every file lives below a private directory of
RAVEN_RUN_DIR and only files made here are changed or removed.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unicodedata
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

FORMAT = "noko-pkg-sha256-v1"
CHECKS = 0


def check(condition, label):
    global CHECKS
    CHECKS += 1
    if not condition:
        sys.exit(f"FAIL: {label}")


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def package_digest(manifest, files):
    typed = {k: v for k, v in manifest.items() if k not in ("integrity", "checksum", "checksumAlgorithm")}
    typed.setdefault("kind", "workflow")
    meta = compact({"packageShape": "workflow", "workflowManifest": typed}).encode()
    data = b"noko-pkg-sha256-v1\0meta\0" + struct.pack(">Q", len(meta)) + meta
    data += b"files\0" + struct.pack(">Q", len(files))
    for path, executable, content in sorted(files, key=lambda f: unicodedata.normalize("NFC", f[0]).encode()):
        name = unicodedata.normalize("NFC", path).encode()
        data += b"file\0" + struct.pack(">Q", len(name)) + name + bytes([executable])
        data += struct.pack(">Q", len(content)) + content
    return "sha256:" + hashlib.sha256(data).hexdigest()


def write(path, content, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content if isinstance(content, bytes) else content.encode())
    path.chmod(mode)


def make_package(root, name, version="1.0.0", workflow_id="example", directory=".", dependencies=(), extra=(), loop=None):
    definition = {"id": workflow_id, "nodes": []}
    if loop is not None:
        definition["loop"] = loop
    relative = "workflow.json" if directory == "." else f"{directory}/workflow.json"
    files = [(relative, 0, compact(definition).encode()), *extra]
    manifest = {"name": name, "version": version, "workflowDirectory": directory}
    if dependencies:
        manifest["dependencies"] = list(dependencies)
    digest = package_digest(manifest, files)
    manifest["integrity"] = {"algorithm": "sha256", "format": FORMAT, "digest": digest}
    for path, executable, content in files:
        write(root / path, content, 0o755 if executable else 0o644)
    write(root / "noko-package.json", compact(manifest))
    return digest, relative


class Store:
    """One installed scope built from nothing but the documented evidence."""

    def __init__(self, lock_root, store_root):
        self.lock_root, self.store_root = lock_root, store_root
        self.entries = {}
        store_root.mkdir(parents=True)
        write(store_root / ".packages.lock", b"", 0o600)
        (store_root / ".pkg-admissions").mkdir(mode=0o700)

    def key(self, name):
        return "".join(c if c.isascii() and (c.isalnum() or c in "._-") else "".join(f"%{b:02X}" for b in c.encode())
                       for c in name)

    def add(self, name, version="1.0.0", workflow_id="example", directory=".", dependencies=()):
        installation = self.store_root / self.key(name)
        digest, relative = make_package(installation, name, version, workflow_id, directory, dependencies)
        entry = {"name": name, "version": version, "kind": "workflow", "source": {"kind": "Installed"},
                 "integrity": {"algorithm": "sha256", "format": FORMAT, "digest": digest},
                 "dependencies": list(dependencies), "plugins": []}
        self.entries[name] = entry
        canonical = dict(entry, dependencies=sorted(dependencies))
        record = {"storeRoot": str(self.store_root), "lockRoot": str(self.lock_root),
                  "installation": str(installation), "name": name, "version": version, "kind": "workflow",
                  "packageDigest": digest, "lockEntryDigest": list(hashlib.sha256(compact(canonical).encode()).digest()),
                  "workflows": [{"id": workflow_id, "relativePath": "" if directory == "." else directory}],
                  "plugin": None}
        envelope = {"schemaVersion": 1, "digest": list(hashlib.sha256(compact(record).encode()).digest()),
                    "record": record}
        write(self.receipt(name), compact(envelope), 0o600)
        self.lock()

    def receipt(self, name):
        return self.store_root / ".pkg-admissions" / f"{self.key(name)}.json"

    def lock(self, file="noko-lock.json"):
        write(self.lock_root / file, compact({"lockfileVersion": 1, "generatedBy": "noko", "packages": self.entries}))


def inventory(root):
    out = []
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        content = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() and not path.is_symlink() else ""
        out.append((str(path.relative_to(root)), info.st_mode, info.st_ino, info.st_size, info.st_mtime_ns, content))
    return out


class Runner:
    def __init__(self, binary, home):
        self.binary, self.home = binary, home

    def environment(self):
        return {"HOME": str(self.home), "XDG_CONFIG_HOME": str(self.home / "xdg"),
                "XDG_DATA_HOME": str(self.home / "xdg-data"), "TMPDIR": str(self.home),
                "TMP": str(self.home), "TEMP": str(self.home), "PATH": "/usr/bin:/bin"}

    def run(self, cwd, *args, **env):
        base = self.environment()
        base.update(env)
        done = subprocess.run([self.binary, "package", *args], cwd=cwd, env=base, capture_output=True, timeout=60)
        return done.returncode, done.stdout.decode(), done.stderr.decode()

    def ok(self, cwd, *args, out=None):
        code, stdout, stderr = self.run(cwd, *args)
        check(code == 0 and stderr == "", f"{args}: exit {code} {stderr!r}")
        if out is not None:
            check(stdout == out, f"{args}: stdout {stdout!r} != {out!r}")
        return stdout

    def fails(self, cwd, message, *args, code=1, **env):
        got, stdout, stderr = self.run(cwd, *args, **env)
        check(got == code and stdout == "" and stderr == f"package: {message}\n",
              f"{args}: exit {got} stdout {stdout!r} stderr {stderr!r}, wanted {message!r}")


def arguments(cli, work):
    for args, message in [
        (("list", "-x"), "unknown option -x"),
        (("list", "--overwrite"), "unknown option --overwrite"),
        (("init", "d", "--workflow-definition-dir", "x"), "unknown option --workflow-definition-dir"),
        (("list", "--scope", "user", "--scope=user"), "duplicate package option"),
        (("list", "--output", "table"), "invalid package output format"),
        (("list", "--limit"), "missing value for --limit"),
        (("list", "--all=true"), "option --all takes no value"),
        (("search", "--authorize-registry=true"), "option --authorize-registry takes no value"),
        (("search", "--authorize-registry", "--authorize-registry"), "duplicate package option"),
        (("validate", "x", "--authorize-registry"), "unknown option --authorize-registry"),
        (("list", "--limit", "-1"), "missing value for --limit"),
        (("list", "--tag="), "missing value for --tag"),
        (("validate", "a", "--all"), "unknown option --all"),
        (("init", "d", "--package-name", "a", "--package-name=b"), "duplicate package option"),
    ]:
        cli.fails(work, message, *args, code=2)
    for args, message in [
        (("init",), "expected one package argument"),
        (("validate", "a", "b"), "expected one package argument"),
        (("list", "a"), "unexpected package argument"),
        (("status", "a", "b"), "unexpected package argument"),
        (("list", "--scope", "global"), "scope must be project or user"),
        (("list", "--limit", "18446744073709551616"), "invalid limit"),
        (("list", "--refresh"), "unsupported package option: --refresh"),
        (("search", "--registry", "main", "--authorize-registry"),
         "registry refresh requires --refresh and a configured --registry ID"),
        (("list", "--limit=-1"), "invalid limit"),
    ]:
        cli.fails(work, message, *args)
    check(cli.ok(work, "list", "--help").startswith("Usage: noko package init"), "help")
    for grant in ("--authorize-registry", "--authorize-registry=true"):
        check(cli.ok(work, "search", grant, "--bad", "--help").startswith("Usage: noko package init"),
              "registry grant help wins")
    check(not (cli.home / ".noko/registries").exists(), "refused registry arguments did not create a cache")
    check(not (work / "d").exists(), "refused init wrote nothing")
    other = subprocess.run([cli.binary, "package", "frobnicate"], cwd=work, env=cli.environment(),
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
    check(b"Usage: noko package init" not in other.stdout and b"unknown package command" not in other.stderr,
          "an unclaimed verb keeps its previous route")


def init_and_validate(cli, faulty, work):
    cli.ok(work, "init", "fresh", out=f"{work / 'fresh'}\n")
    expected = {"name": "fresh", "version": "0.1.0", "workflowDirectory": "."}
    definition = (work / "fresh/workflow.json").read_bytes()
    digest = package_digest(expected, [("workflow.json", 0, definition)])
    check(json.loads((work / "fresh/noko-package.json").read_text())["integrity"]["digest"] == digest, "init digest")
    check(sorted(os.listdir(work / "fresh")) == ["noko-package.json", "workflow.json"], "init leaves the pair only")
    cli.ok(work, "validate", "fresh", out=f"fresh 0.1.0 {digest}\n")
    cli.ok(work, "validate", "fresh", "--output=json",
           out=compact({"digest": digest, "name": "fresh", "version": "0.1.0"}) + "\n")
    before = inventory(work)
    cli.fails(work, "manifest exists; use --overwrite", "init", "fresh")
    cli.fails(work, "refusing to replace existing content", "init", "fresh", "--overwrite")
    cli.fails(work, "refusing to initialize the working directory or its ancestor", "init", ".")
    cli.fails(work, "invalid package name", "init", "Bad")
    cli.fails(work, "destination parent is missing or unsafe", "init", "absent/leaf")
    check(inventory(work) == before, "refused init changed nothing")

    (work / "empty-é").mkdir()
    cli.ok(work, "init", "empty-é", "--package-name", "accented", "--output", "json",
           out=compact({"directory": str(work / "empty-é"), "name": "accented"}) + "\n")
    cli.ok(work, "validate", "empty-é")
    (work / "occupied").mkdir()
    write(work / "occupied/keep", "keep\n")
    cli.fails(work, "destination is not empty", "init", "occupied")
    (work / "occupied/.git").mkdir()
    cli.fails(work, "destination is not empty", "init", "occupied")
    check((work / "occupied/keep").read_text() == "keep\n", "content preserved")

    # Interruption in an empty destination leaves residue that is refused.
    (work / "cut").mkdir()
    code, out, _ = faulty.run(work, "init", "cut", NOKO_PKG_FAULT="stop-publish")
    check(code == 70 and out == "" and not (work / "cut/noko-package.json").exists(), "interrupted init")
    residue = inventory(work / "cut")
    cli.fails(work, "destination is not empty", "init", "cut")
    check(inventory(work / "cut") == residue, "residue is never swept")
    code, _, _ = faulty.run(work, "init", "later", NOKO_PKG_FAULT="stop-rename")
    check(code == 70 and not (work / "later").exists(), "interrupted before publication")
    cli.ok(work, "init", "later")
    (work / "raced").mkdir()
    faulty.fails(work, "destination changed during init", "init", "raced", NOKO_PKG_FAULT="sentinel-publish")
    check(os.listdir(work / "raced") == ["sentinel"], "only the competing file remains")

    write(work / "plain", "file\n")
    (work / "bare").mkdir()
    (work / "alias").symlink_to(work / "bare")
    write(work / "repo/.git/HEAD", "ref: refs/heads/main\n")
    before = inventory(work)
    cli.fails(work, "destination is not a directory", "init", "plain")
    cli.fails(work, "destination is not a directory", "init", "alias")
    cli.fails(work, "destination is not empty", "init", "repo")
    check(inventory(work) == before, "files, links and repository roots are preserved")


def layouts(cli, work):
    make_package(work / "pkg", "typed-package", directory="flows/example",
                 extra=[("bin/run", 1, b"never executed\n"), ("caf\u00e9.txt", 0, b"hello\n"), ("empty", 0, b"")])
    write(work / "pkg/.git/config", "ignored\n")
    (work / "sub").mkdir()
    line = cli.ok(work / "sub", "validate", "../pkg")
    check(line.startswith("typed-package 1.0.0 sha256:"), "validate text")
    cli.ok(work / "sub", "validate", "../sub/../pkg", out=line)
    cli.fails(work / "sub", "cannot resolve '..' in path", "validate", "../missing/../pkg")
    (work / "link").symlink_to(work / "pkg")
    cli.fails(work, "cannot open package directory", "validate", "link")

    good = json.loads((work / "pkg/noko-package.json").read_text())
    original = (work / "pkg/noko-package.json").read_bytes()

    def variant(message, **changes):
        value = {k: v for k, v in {**good, **changes}.items() if v is not None}
        write(work / "pkg/noko-package.json", compact(value))
        cli.fails(work, message, "validate", "pkg")

    variant("INVALID_MANIFEST: missing package version", version=None)
    variant("INVALID_MANIFEST: empty package version", version=" ")
    variant("INVALID_MANIFEST: missing integrity", integrity=None)
    variant("INVALID_MANIFEST: invalid integrity", integrity={"algorithm": "md5", "digest": "0" * 32})
    variant("INVALID_MANIFEST: unsupported or malformed field", surprise=1)
    variant("INVALID_MANIFEST: unsafe package-relative path", workflowDirectory="flows/../flows")
    variant("package digest mismatch", description="changed")
    write(work / "pkg/noko-package.json", original[:-1] + b',"name":"again"}')
    cli.fails(work, "INVALID_MANIFEST: malformed JSON", "validate", "pkg")
    write(work / "pkg/noko-package.json", original)
    write(work / "pkg/riela-package.json", original)
    cli.fails(work, "DUPLICATE_MANIFEST", "validate", "pkg")
    (work / "pkg/riela-package.json").unlink()
    write(work / "pkg/noko-plugin.toml", "id = 'x'\n")
    cli.fails(work, "unsupported combined package: noko-plugin.toml", "validate", "pkg")
    (work / "pkg/noko-plugin.toml").unlink()
    cli.ok(work, "validate", "pkg", out=line)
    (work / "blank").mkdir()
    cli.fails(work, "missing manifest", "validate", "blank")


def author(root, typed, files, authored=None, algorithm="algorithm"):
    """Write authored manifest bytes pinned to the digest of the typed form."""
    digest = package_digest(typed, files)
    manifest = dict(typed if authored is None else authored)
    manifest["integrity"] = {algorithm: "sha256", "format": FORMAT, "digest": "sha256:" + digest[7:].upper()}
    for path, executable, content in files:
        write(root / path, content, 0o755 if executable else 0o644)
    write(root / "noko-package.json", compact(manifest))
    return digest


def definition(workflow_id):
    return compact({"id": workflow_id, "nodes": []}).encode()


def canonical_forms(cli, work):
    files = [("workflow.json", 0, definition("example"))]
    common = {"name": "canon", "version": "1.0.0", "workflowDirectory": ".", "tags": []}
    typed = dict(common, minNokoVersion="1",
                 environmentVariables=["A", {"name": "B", "required": True, "secret": False}])
    authored = dict(common, minimumRielaVersion="1", description=None, environmentVariables=["A", {"name": "B"}])
    digest = author(work / "canon", typed, files, authored, "digestAlgorithm")
    line = f"canon 1.0.0 {digest}\n"
    cli.ok(work, "validate", "canon", out=line)
    (work / "canon/noko-package.json").rename(work / "canon/riela-package.json")
    cli.ok(work, "validate", "canon", out=line)

    # A decomposed name on disk is framed by its composed spelling.
    named = {"name": "nfd", "version": "1.0.0", "workflowDirectory": "."}
    accented = work / "nfd" / "cafe\u0301.txt"
    digest = author(work / "nfd", named, [*files, (accented.name, 0, b"hello\n")])
    cli.ok(work, "validate", "nfd", out=f"nfd 1.0.0 {digest}\n")

    author(work / "nfd", named, files)
    accented.unlink()
    (work / "nfd/workflow.json").chmod(0o755)
    cli.fails(work, "package digest mismatch", "validate", "nfd")
    (work / "nfd/workflow.json").chmod(0o644)
    cli.ok(work, "validate", "nfd")
    (work / "nfd/link").symlink_to("workflow.json")
    cli.fails(work, "unsupported package entry", "validate", "nfd")
    (work / "nfd/link").unlink()
    os.mkfifo(work / "nfd/pipe")
    cli.fails(work, "unsupported package entry", "validate", "nfd")
    (work / "nfd/pipe").unlink()

    author(work / "twice", dict(common, workflows=["a", "b"]),
           [("a/workflow.json", 0, definition("same")), ("b/workflow.json", 0, definition("same"))])
    cli.fails(work, "duplicate workflow id: same", "validate", "twice")
    author(work / "gone", dict(common, workflows=["nope"]), files)
    cli.fails(work, "missing workflow definition: nope/workflow.json", "validate", "gone")
    author(work / "clash", dict(common, minNokoVersion="1", minimumRielaVersion="1"), files)
    cli.fails(work, "INVALID_MANIFEST: unsupported or malformed field", "validate", "clash")


def unsupported_plugins(cli, work):
    """The contract refuses a top level plugin list even when the digest agrees."""
    files = [("workflow.json", 0, definition("example"))]
    plugin = {"name": "p", "version": "1", "sourcePath": "p"}
    for field in ("plugins", "addons"):
        for label, listed in ((field, [plugin]), (f"empty-{field}", [])):
            common = {"name": label, "version": "1.0.0", "workflowDirectory": "."}
            author(work / label, dict(common, plugins=listed), files, dict(common, **{field: listed}))
            code, out, err = cli.run(work, "validate", label)
            check(code == 1 and out == "" and err.startswith("package: ") and "unsupported" in err,
                  f"top level {label} is unsupported: exit {code} {out!r} {err!r}")
            check(err == "package: unsupported top level plugin list\n", f"{label} refusal reason: {err!r}")
            # The workflow manifest contract admits the same authored bytes.
            done = subprocess.run([cli.binary, "workflow", "manifest", "validate", f"{label}/noko-package.json"],
                                  cwd=work, env=cli.environment(), capture_output=True, timeout=60)
            check((done.returncode, done.stdout, done.stderr) == (0, b"manifest is valid\n", b""),
                  f"workflow manifest admits {label}: {done.returncode} {done.stdout!r} {done.stderr!r}")

    # Only the top level manifest field counts. The words elsewhere are data.
    nested = compact({"id": "example", "nodes": [], "plugins": [plugin], "addons": []}).encode()
    words = {"name": "words", "version": "1.0.0", "workflowDirectory": ".", "tags": ["plugins", "addons"]}
    digest = author(work / "words", words, [("workflow.json", 0, nested)])
    cli.ok(work, "validate", "words", out=f"words 1.0.0 {digest}\n")


def installed(cli, faulty, project, home):
    empty = '{"command":"list","dryRun":false,"message":"no packages found","packages":[],"scope":"package"}\n'
    cli.ok(project, "list", out="no packages found\n")
    cli.ok(project, "list", "--all", "--output", "json", out=empty)
    cli.ok(project, "status", out="")
    cli.ok(project, "status", "--output", "json", out='{"packages":[]}\n')
    check(os.listdir(project) == [], "empty reads create nothing")

    local = Store(project, project / ".noko/packages")
    local.add("gamma", workflow_id="g")
    local.add("beta", "2.0.0", workflow_id="b", directory="flows/b")
    local.add("alpha", workflow_id="a", dependencies=["beta"])
    user = Store(home / ".noko", home / ".noko/packages")
    user.add("@team/tool", "3.0.0")
    user.add("alpha", "9.0.0")

    rows = "alpha\t1.0.0\nbeta\t2.0.0\ngamma\t1.0.0\n"
    every = rows + "@team/tool\t3.0.0\nalpha\t9.0.0\n"
    before = inventory(project.parent), inventory(home)
    cli.ok(project, "list", out=rows)
    cli.ok(project, "status", out=rows)
    cli.ok(project, "list", "--all", out=every)
    cli.ok(project, "list", "--scope", "user", "--all", out=every)
    cli.ok(project, "list", "--scope=user", out="@team/tool\t3.0.0\nalpha\t9.0.0\n")
    cli.ok(project, "status", "alpha", "--all", out="alpha\t1.0.0\nalpha\t9.0.0\n")
    cli.ok(project, "status", "alph", out="")
    cli.ok(project, "list", "--limit", "0", out="no packages found\n")
    cli.ok(project, "list", "--all", "--limit", "4", out=rows + "@team/tool\t3.0.0\n")
    expected = [local.entries[n] for n in ("alpha", "beta", "gamma")]
    cli.ok(project, "list", "--output", "json", out=compact({"packages": expected}) + "\n")
    check((inventory(project.parent), inventory(home)) == before, "reads never write either scope")

    directories = [p for p in project.parent.rglob("*") if p.is_dir() and not p.is_symlink()]
    for path in directories:
        path.chmod(path.stat().st_mode & ~0o222)
    try:
        cli.ok(project, "list", "--all", out=every)
    finally:
        for path in directories:
            path.chmod(path.stat().st_mode | 0o200)

    filters(cli, project, home)
    corruptions(cli, faulty, project, local, rows)


def filters(cli, project, home):
    write(project / ".noko/workflow-packages/registries.json", compact({"registries": [
        {"id": "main", "url": "https://github.com/Owner/Repo", "localPath": "reg"}]}))

    def index(root, *records):
        write(root / "registry-index.json", compact({"packages": [
            {"name": n, "directory": ".", "tags": t, "backends": b} for n, t, b in records]}))

    index(project / "reg", ("alpha", ["Review"], ["codex"]), ("beta", ["x"], ["claude"]))
    index(Path(f"{project}-packages"), ("alpha", ["late"], []), ("gamma", ["\u00c9t\u00e9"], []))
    before = inventory(project.parent)
    cli.ok(project, "list", "--tag", "review", "--tag", "x", out="alpha\t1.0.0\nbeta\t2.0.0\n")
    cli.ok(project, "list", "--tag", "x", "--backend", "codex", out="no packages found\n")
    cli.ok(project, "list", "--backend", "CODEX", "--backend", "claude", out="alpha\t1.0.0\nbeta\t2.0.0\n")
    cli.ok(project, "list", "--tag", "\u00e9T\u00c9", out="gamma\t1.0.0\n")
    cli.ok(project, "list", "--tag", "late", out="no packages found\n")
    cli.ok(project, "status", "beta", "--tag", "x", out="beta\t2.0.0\n")
    cli.ok(project, "list", "--registry", "main", out="alpha\t1.0.0\nbeta\t2.0.0\ngamma\t1.0.0\n")
    cli.ok(project, "list", "--registry", "https://github.com/owner/repo.git", "--tag", "x", out="beta\t2.0.0\n")
    cli.fails(project, "package registry not found: nope", "list", "--registry", "nope")
    cli.fails(project, "unsupported filter value", "list", "--tag", "\u0130")
    check(inventory(project.parent) == before, "filtered reads never write")
    write(project / "reg/registry-index.json", "{")
    cli.fails(project, "invalid registry index", "list", "--tag", "x")
    cli.ok(project, "list", out="alpha\t1.0.0\nbeta\t2.0.0\ngamma\t1.0.0\n")
    (project / "reg/registry-index.json").unlink()
    (project / "reg/packages").mkdir()
    cli.fails(project, "unsupported registry root: packages without registry-index.json", "list", "--tag", "x")
    (project / "reg/packages").rmdir()
    config = project / ".noko/workflow-packages/registries.json"
    fallback = project / ".riela/workflow-packages/registries.json"
    write(fallback, config.read_bytes())
    write(config, "[]")
    cli.fails(project, "invalid registry config", "list", "--tag", "x")
    config.unlink()
    # Without the first root's index the later root now holds the first record.
    cli.ok(project, "list", "--tag", "late", out="alpha\t1.0.0\n")
    cli.ok(project, "list", "--tag", "\u00e9t\u00e9", out="gamma\t1.0.0\n")

    good = {"id": "main", "url": "https://github.com/Owner/Repo"}
    for message, registries in [
        ("duplicate registry ID", [good, good]),
        ("invalid registry ID", [dict(good, id="-x")]),
        ("invalid registry URL", [dict(good, url="http://github.com/a/b")]),
        ("invalid registry branch", [dict(good, defaultBranch="a..b")]),
    ]:
        write(config, compact({"registries": registries}))
        cli.fails(project, message, "list", "--tag", "x")
    config.unlink()

    user_config = home / ".noko/workflow-packages/registries.json"
    write(user_config, compact({"registries": [dict(good, localPath="reg")]}))
    index(home / "reg", ("alpha", ["u"], []))
    cli.ok(project, "list", "--scope", "user", "--tag", "u", out="alpha\t9.0.0\n")
    cli.ok(project, "list", "--all", "--tag", "u", out="alpha\t9.0.0\n")
    for message, body in [
        ("invalid registry index", '{"packages":[],"packages":[]}'),
        ("invalid registry index record", compact({"packages": [{"name": "alpha", "directory": "../x"}]})),
    ]:
        write(home / "reg/registry-index.json", body)
        cli.fails(project, message, "list", "--scope", "user", "--tag", "u")
    user_config.unlink()
    shutil.rmtree(home / "reg")


def corruptions(cli, faulty, project, store, rows):
    def damaged(message, path, content, mode=None):
        original = path.read_bytes() if path.exists() else None
        old_mode = path.stat().st_mode & 0o777 if original is not None else 0o600
        write(path, content, mode if mode is not None else old_mode)
        cli.fails(project, message, "list")
        cli.fails(project, message, "status", "gamma")
        if original is None:
            path.unlink()
        else:
            write(path, original, old_mode)
        cli.ok(project, "list", out=rows)

    lock = project / "noko-lock.json"
    text = lock.read_text()
    damaged("malformed lockfile", lock, "{")
    damaged("unsupported lockfile", lock, text.replace('"lockfileVersion":1', '"lockfileVersion":2'))
    damaged("stale installation evidence: Fingerprint", lock, text.replace('{"kind":"Installed"}', '{"kind":"Archive"}', 1))
    damaged("package store has an interrupted transaction", store.store_root / ".pkg-txn.json", "{}")
    receipt = store.receipt("beta")
    body = receipt.read_text()
    damaged("malformed admission receipt", receipt, body + " ")
    damaged("untrusted admission receipt", receipt, body, 0o644)
    damaged("package digest mismatch", store.store_root / "beta/extra", "new\n")

    # A receipt recorded for another root is stale here.
    moved = json.loads(body)
    moved["record"]["lockRoot"] = "/elsewhere"
    moved["digest"] = list(hashlib.sha256(compact(moved["record"]).encode()).digest())
    damaged("stale installation evidence: Roots_Changed", receipt, compact(moved))

    saved = receipt.with_suffix(".saved")
    receipt.rename(saved)
    cli.fails(project, "incomplete installation evidence: admission receipt", "list")
    saved.rename(receipt)
    cli.ok(project, "list", out=rows)

    damaged("malformed lockfile", lock, text.replace('"packages":{', '"packages":{"alpha":{},', 1))
    damaged("unsupported lockfile entry", lock, text.replace('"plugins":[]', '"addons":[],"plugins":[]', 1))
    damaged("unsupported admission receipt", receipt, body.replace('"schemaVersion":1', '"schemaVersion":2'))
    damaged("stale installation evidence: Roots_Changed", store.receipt("alpha"), body)
    orphan = json.loads(body)
    orphan["record"]["workflows"][0]["id"] = "orphan"
    orphan["digest"] = list(hashlib.sha256(compact(orphan["record"]).encode()).digest())
    damaged("stale installation evidence: Workflows", receipt, compact(orphan))

    def displaced(message, path, link):
        aside = path.with_name(path.name + ".aside")
        path.rename(aside)
        if link:
            path.symlink_to(aside)
        cli.fails(project, message, "list")
        if link:
            path.unlink()
        aside.rename(path)
        cli.ok(project, "list", out=rows)

    displaced("incomplete installation evidence: store guard", store.store_root / ".packages.lock", False)
    displaced("incomplete installation evidence: package store", store.store_root, False)
    displaced("unsafe package store", store.store_root, True)
    displaced("unsafe installation", store.store_root / "beta", True)

    with open(store.store_root / ".packages.lock", "rb") as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        cli.fails(project, "package store is busy", "list")
    cli.ok(project, "list", out=rows)

    # Receipts name absolute roots, so a copied scope is not an installation.
    moved_root = project.parent / "moved"
    shutil.copytree(project, moved_root, symlinks=True)
    cli.fails(moved_root, "stale installation evidence: Roots_Changed", "list")
    shutil.rmtree(moved_root)

    removed = dict(store.entries)
    del store.entries["beta"]
    store.lock()
    cli.fails(project, "unresolved package dependencies: alpha", "list")
    store.entries = removed
    store.lock()

    # The legacy name is read only when the current one is absent.
    write(project / "riela-lock.json", "{")
    cli.ok(project, "list", out=rows)
    (project / "riela-lock.json").unlink()

    write(project / "noko-lock.next", text + "\n")
    faulty.fails(project, "package evidence changed while reading", "list", NOKO_PKG_FAULT="mutate-read",
                 NOKO_PKG_FAULT_DIR=str(project))
    cli.ok(project, "list", out=rows)


def main():
    if len(sys.argv) != 4 or not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("usage: cli.py DEBUG SPEED FAULT through .raven/raven builds run")
    debug, speed, fault = (str(Path(p).resolve()) if p else "" for p in sys.argv[1:])
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
    for binary in check_modes.given((debug, speed)):
        root = Path(tempfile.mkdtemp(prefix="pkg-cli.", dir=run_dir)).resolve()
        try:
            for name in ("home", "args", "init", "layouts", "forms", "plugins", "scope/project"):
                (root / name).mkdir(parents=True)
            cli = Runner(binary, root / "home")
            faulty = Runner(fault, root / "home")
            arguments(cli, root / "args")
            init_and_validate(cli, faulty, root / "init")
            layouts(cli, root / "layouts")
            installed(cli, faulty, root / "scope/project", root / "home")
            canonical_forms(cli, root / "forms")
            unsupported_plugins(cli, root / "plugins")
        finally:
            shutil.rmtree(root)
    print(f"local package CLI checks passed: {CHECKS}")


if __name__ == "__main__":
    main()
