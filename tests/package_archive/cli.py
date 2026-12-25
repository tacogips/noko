"""Real-binary acceptance of local `noko package pack|registry|search`.

Usage: python -B cli.py DEBUG_NOKO SPEED_NOKO FAULT_NOKO

ZIP decoding, digests and canonical JSON are computed here independently of the
implementation. Every file lives below a private directory of RAVEN_RUN_DIR.
"""
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import zipfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

SHARED = Path(__file__).resolve().parent.parent / "local_package_contracts" / "cli.py"
SPEC = importlib.util.spec_from_file_location("package_contracts", SHARED)
contracts = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(contracts)
check, compact, write = contracts.check, contracts.compact, contracts.write
make_package, package_digest, inventory = contracts.make_package, contracts.package_digest, contracts.inventory

NAME = "@example/analysis"
ASSET = "%40example%2Fanalysis-1.0.0.nokopkg"
URL = "https://github.com/owner/repo"
ROW_ORDER = ["name", "directory", "archiveURL", "archiveSHA256", "version", "kind", "tags", "backends",
             "workflow", "workflowIds", "requiredEnvironment", "dependencies", "integrity", "plugins", "addons"]
BIG = bytes(i * 31 % 251 for i in range(100_000))


def pretty(value, sort):
    return json.dumps(value, indent=2, sort_keys=sort, ensure_ascii=False) + "\n"


def digest_files(manifest_path):
    """Extracted files that take part in the v1 digest."""
    root = manifest_path.parent
    files = []
    for path in root.rglob("*"):
        parts = path.relative_to(root).parts
        if not path.is_file() or any(p in (".DS_Store", "__MACOSX", ".git", ".hg", ".svn") for p in parts):
            continue
        name = "/".join(parts)
        if name != "noko-package.json":
            files.append((name, 1 if path.stat().st_mode & 0o100 else 0, path.read_bytes()))
    return files


def unpack(archive, destination):
    with zipfile.ZipFile(archive) as z:
        check(z.testzip() is None, "every CRC verifies")
        for info in z.infolist():
            target = destination / info.filename
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                write(target, z.read(info), (info.external_attr >> 16) & 0o777)


def headers(archive, names):
    data = archive.read_bytes()
    with zipfile.ZipFile(archive) as z:
        check([i.filename for i in z.infolist()] == names, f"depth first order {[i.filename for i in z.infolist()]}")
        for info in z.infolist():
            directory = info.filename.endswith("/")
            check(info.compress_type == (0 if directory else 8), f"method of {info.filename}")
            check(info.flag_bits == 0x800 and info.date_time == (1980, 1, 1, 0, 0, 0), "flags and DOS epoch")
            unix = info.external_attr >> 16
            check(stat.S_ISDIR(unix) if directory else stat.S_ISREG(unix), "unix type")
            check(bool(info.external_attr & 16) == directory, "DOS directory bit")
            at = info.header_offset
            local = data[at:at + 30]
            check(local[:4] == b"PK\x03\x04", "local signature")
            check(int.from_bytes(local[14:18], "little") == info.CRC, "local CRC")
            check(int.from_bytes(local[18:22], "little") == info.compress_size, "local compressed size")
            check(int.from_bytes(local[22:26], "little") == info.file_size, "local size")


def authored(source, name="direct", extra=()):
    files = [("big.bin", 0, BIG), ("empty.txt", 0, b""), ("run.sh", 1, b"#!/bin/sh\n"), *extra]
    make_package(source, name, extra=files)
    write(source / ".DS_Store", b"finder")
    write(source / "__MACOSX" / "x", b"resource")
    write(source / ".git" / "config", b"omitted")
    (source / "empty-dir").mkdir()


def packing(cli, faulty, work):
    source = work / "src"
    authored(source)
    cli.ok(work, "pack", "src", out="")
    archive = work / "src.nokopkg"
    check(stat.S_IMODE(archive.stat().st_mode) == 0o600, "private archive")
    names = [".DS_Store", "__MACOSX/", "__MACOSX/x", "big.bin", "empty-dir/", "empty.txt",
             "noko-package.json", "run.sh", "workflow.json"]
    headers(archive, names)
    out = work / "extracted"
    out.mkdir()
    unpack(archive, out)
    check((out / "big.bin").read_bytes() == BIG and (out / "empty.txt").read_bytes() == b"", "payloads")
    check((out / "run.sh").stat().st_mode & 0o111 != 0, "executable mode")
    manifest = json.loads((out / "noko-package.json").read_text())
    digest = package_digest(manifest, digest_files(out / "noko-package.json"))
    check(digest == manifest["integrity"]["digest"], "recomputed digest of extracted bytes")
    cli.ok(work, "validate", "extracted", out=f"direct 1.0.0 {digest}\n")

    first = archive.read_bytes()
    cli.fails(work, "destination exists; use --overwrite", "pack", "src")
    check(archive.read_bytes() == first, "refused overwrite kept bytes")
    make_package(source, "direct", "2.0.0", extra=[("big.bin", 0, BIG[::-1]), ("empty.txt", 0, b""),
                                                   ("run.sh", 1, b"#!/bin/sh\n")])
    cli.ok(work, "pack", "src", "--overwrite", out="")
    with zipfile.ZipFile(archive) as z:
        check(z.read("big.bin") == BIG[::-1], "restamped replacement")

    authored(work / "outer" / "inner")
    cli.ok(work, "pack", "outer", "--destination", "wrapped.zip", out="")
    with zipfile.ZipFile(work / "wrapped.zip") as z:
        check("inner/noko-package.json" in z.namelist() and "inner/" in z.namelist(), "wrapper names kept")

    refusals = work / "refusals"
    authored(refusals / "linked")
    (refusals / "linked" / ".git" / "link").symlink_to("config")
    authored(refusals / "legacy")
    manifest = json.loads((refusals / "legacy" / "noko-package.json").read_text())
    write(refusals / "legacy" / "noko-package.json", compact(dict(manifest, checksum="abc")))
    authored(refusals / "stale")
    write(refusals / "stale" / "empty.txt", b"changed")
    authored(refusals / "good")
    (refusals / "bare").mkdir()
    before = inventory(refusals)
    cli.fails(refusals, "unsupported package entry", "pack", "linked")
    cli.fails(refusals, "unsupported legacy checksum", "pack", "legacy")
    cli.fails(refusals, "package digest mismatch", "pack", "stale")
    cli.fails(refusals, "missing manifest", "pack", "bare")
    cli.fails(refusals, "destination is inside the package source", "pack", "good", "--destination", "good/self.zip")
    check(inventory(refusals) == before, "refusals leave no effects")

    for fault, message in [("cancel", "cancelled"), ("fail-flush", "cannot flush the destination")]:
        faulty.fails(refusals, message, "pack", "good", NOKO_PKG_FAULT=fault)
        check(inventory(refusals) == before, f"{fault} removes only owned staging")
    faulty.fails(refusals, "destination changed during the operation", "pack", "good",
                 NOKO_PKG_FAULT="race-destination")
    check((refusals / "good.nokopkg").read_bytes() == b"competing writer\n", "competitor preserved")
    (refusals / "good.nokopkg").unlink()
    code, stdout, _ = faulty.run(refusals, "pack", "good", NOKO_PKG_FAULT="stop-commit")
    check(code == 70 and stdout == "" and not (refusals / "good.nokopkg").exists(), "interrupted before commit")
    faulty.fails(refusals, "inputs changed during the operation", "pack", "good", NOKO_PKG_FAULT="sentinel-pack")
    check(not (refusals / "good.nokopkg").exists(), "stale inputs commit nothing")
    (refusals / "good" / "sentinel").unlink()
    cli.ok(refusals, "pack", "good", out="")


def configuration(cli, project):
    cli.ok(project, "registry", "list", out="")
    before = inventory(project)
    cli.ok(project, "registry", "add", "demo", URL, "--check", out="")
    cli.fails(project, "invalid registry URL", "registry", "add", "demo", "http://example.invalid/x")
    cli.fails(project, "expected registry ID", "registry", "add")
    cli.fails(project, "expected registry URL", "registry", "add", "demo")
    cli.fails(project, "unexpected package argument", "registry", "add", "a", "b", "c")
    cli.fails(project, "registry not found: demo", "registry", "remove", "demo")
    cli.fails(project, "Usage: noko package registry <add|list|remove|index> [arguments]",
              "registry", "drop", "demo", code=2)
    cli.fails(project, "Usage: noko package registry <add|list|remove|index> [arguments]", "registry", code=2)
    check(inventory(project) == before, "check and refusals create nothing")

    cli.ok(project, "registry", "add", "demo", URL, out="")
    folder = project / ".noko" / "workflow-packages"
    config = folder / "registries.json"
    check(stat.S_IMODE(folder.stat().st_mode) == 0o700, "private folder")
    check(stat.S_IMODE(config.stat().st_mode) == 0o600, "private config")
    row = json.loads(config.read_text())["registries"][0]
    check(list(row) == ["id", "url", "defaultBranch", "registeredAt", "updatedAt"], "typed member order")
    check(row["registeredAt"] == row["updatedAt"]
          and re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", row["registeredAt"]), "timestamps")
    check(config.read_text() == json.dumps({"registries": [row]}, indent=2), "pretty bytes without final LF")
    cli.ok(project, "registry", "list", out=f"demo {URL}\n")
    cli.ok(project, "registry", "list", "--output", "json", "--check", out=compact({"registries": [row]}) + "\n")
    cli.ok(project, "registry", "list", "--registry", "demo", "--registry-url", URL + "/other", out="")
    cli.fails(project, "duplicate registry ID", "registry", "add", "demo", URL)


def indexing(cli, faulty, project):
    root = project.parent / "project-packages"
    package = root / "packages" / "@example" / "analysis"
    make_package(package, NAME)
    release = root / "releases" / "download" / "1.0.0"
    release.mkdir(parents=True)
    cli.ok(project, "pack", str(package), "--destination", str(release / ASSET), out="")
    args = ("registry", "index", str(root), "--registry", "demo", "--registry-url", URL)
    cli.fails(project, "registry index is stale", *args, "--check")
    cli.ok(project, *args, out="")
    default = root / "registry-index.json"
    index = json.loads(default.read_text())
    check(default.read_text() == pretty(index, True), "default index sorts every key")
    row = index["packages"][0]
    check(index["schemaVersion"] == 1 and index["registry"] == {"id": "demo", "url": URL}, "header")
    check(row["directory"] == "packages/@example/analysis" and row["workflowIds"] == ["example"], "row")
    check(row["archiveURL"] == f"{URL}/releases/download/1.0.0/{ASSET}", "asset encoded once")
    asset = (root / row["directory"]).parents[2] / "releases" / "download" / row["version"] / ASSET
    check(row["archiveSHA256"] == "sha256:" + hashlib.sha256(asset.read_bytes()).hexdigest(), "archive bytes")
    unchanged = default.stat().st_mtime_ns
    cli.ok(project, *args, out="")
    cli.ok(project, *args, "--check", out="")
    check(default.stat().st_mtime_ns == unchanged, "identical default index is not rewritten")

    explicit = project / "published.json"
    cli.fails(project, "cannot read registry index", *args, "--destination", "published.json", "--check")
    cli.ok(project, *args, "--destination", "published.json", out="")
    typed = json.loads(explicit.read_text())
    check(typed == index and explicit.read_text() == pretty(typed, False), "explicit layout")
    check(list(typed) == ["schemaVersion", "registry", "packages"], "typed header order")
    check(list(typed["packages"][0]) == ROW_ORDER, f"typed row order {list(typed['packages'][0])}")
    cli.ok(project, *args, "--destination", "published.json", "--check", out="")
    cli.fails(project, "destination is inside the registry sources", *args, "--destination",
              str(package / "index.json"))

    make_package(package, NAME, extra=[("note.txt", 0, b"new")])
    saved = default.read_bytes()
    cli.fails(project, "registry index is stale", *args, "--check")
    holder = os.open(root, os.O_RDONLY)
    try:
        fcntl.flock(holder, fcntl.LOCK_EX)
        cli.fails(project, "destination is busy", *args)
    finally:
        os.close(holder)
    faulty.fails(project, "cannot flush the destination", *args, NOKO_PKG_FAULT="fail-flush")
    check(default.read_bytes() == saved, "failed writes keep the prior index")
    cli.ok(project, *args, out="")
    fresh = json.loads(default.read_text())["packages"][0]
    check(fresh["integrity"]["digest"] != row["integrity"]["digest"], "new digest observed")
    return fresh


def searching(cli, project, row):
    line = f"{NAME}  example  demo  -  -\nNext: noko workflow package\n"
    cli.ok(project, "search", out=line)
    cli.ok(project, "search", "ANALYSIS", "--registry", URL, out=line)
    cli.ok(project, "search", "example", out=line)
    cli.ok(project, "search", "absent", out="\n")
    cli.ok(project, "search", "--limit", "0", out="\n")
    cli.ok(project, "search", "--tag", "none", out="\n")
    cli.ok(project, "search", "--backend", "none", out="\n")
    found = json.loads(cli.ok(project, "search", "--output", "json"))
    check(found == {"packages": [row]}, f"search returns the indexed row {found}")
    cli.fails(project, "unsupported package option: --refresh", "search", "--refresh")
    cli.fails(project, "expected at most one query", "search", "a", "b")
    cli.fails(project, "invalid limit", "search", "--limit", "x")
    empty = project.parent / "empty"
    empty.mkdir()
    cli.fails(empty, "no local registry roots found", "search")

    store = contracts.Store(project, project / ".noko" / "packages")
    store.add(NAME)
    cli.ok(project, "list", "--registry", "demo", out=f"{NAME}\t1.0.0\n")


def external(cli, project):
    other = project.parent / "external"
    config = other / ".noko" / "workflow-packages" / "registries.json"
    entry = {"id": "ext", "url": URL, "localPath": "local"}
    write(config, compact({"registries": [entry]}))
    rows = [{"name": "tool", "directory": "packages/tool", "kind": "node-addon", "title": "Helper",
             "checksum": {"algorithm": "sha256", "value": "0"}, "unknown": 1,
             "workflow": {"directory": "flows/inferred"},
             "addons": [{"name": "plug", "execution": {"kind": "container"}}]},
            {"name": "alpha", "directory": ".", "tags": ["One"], "backends": ["codex"]}]
    index = other / "local" / "registry-index.json"
    write(index, compact({"packages": rows}))
    before = inventory(other)
    tool = "tool  inferred  ext  -  Helper\n"
    alpha = "alpha  -  ext  One  -\n"
    hint = "Next: noko workflow package\n"
    cli.ok(other, "search", out=alpha + tool + hint)
    cli.ok(other, "search", "--limit", "1", out=alpha + hint)
    for query in ("plug", "CONTAINER", "helper", "inferred"):
        cli.ok(other, "search", query, out=tool + hint)
    cli.ok(other, "search", "--tag", "one", "--tag", "two", "--backend", "CODEX", out=alpha + hint)
    cli.ok(other, "search", "--all", out=alpha + tool + hint)
    check(inventory(other) == before, "search writes nothing")

    write(index, '{"packages":[],"packages":[]}')
    cli.fails(other, "invalid registry index", "search")
    write(index, compact({"packages": [{"name": "x", "directory": "../x"}]}))
    cli.fails(other, "invalid registry index record", "search", "--limit", "0")
    write(index, compact({"packages": []}))
    cli.ok(other, "search", out="\n")
    index.unlink()
    make_package(other / "local" / "packages" / "tree", "tree")
    cli.ok(other, "search", out="tree  example  ext  -  -\n" + hint)
    check(not index.exists(), "a package tree is not indexed by search")
    write(config, compact({"registries": [dict(entry, localPath="")]}))
    cli.fails(other, "empty registry localPath", "search")


def destinations(cli, work):
    """Links, `..` paths, config bases, legacy config and wrapped index rows."""
    authored(work / "src")
    target = work / "target.bin"
    write(target, b"keep me")
    (work / "symbolic.nokopkg").symlink_to(target)
    os.link(target, work / "hard.nokopkg")
    before = inventory(work)
    for name in ("symbolic.nokopkg", "hard.nokopkg"):
        cli.fails(work, "unsafe destination", "pack", "src", "--destination", name, "--overwrite")
    check(inventory(work) == before, "linked destinations are untouched")
    cli.ok(work, "pack", "src/empty-dir/..", "--destination=parent.zip", out="")
    with zipfile.ZipFile(work / "parent.zip") as z:
        check("noko-package.json" in z.namelist(), "parent component resolved")

    base = work / "base"
    legacy = base / ".riela" / "workflow-packages" / "registries.json"
    old = {"id": "old", "url": URL, "defaultBranch": "main"}
    write(legacy, compact({"registries": [old]}))
    saved = legacy.read_bytes()
    cli.ok(work, "registry", "add", "--registry", "new", "--registry-url", URL + "2",
           "--destination", "base", out="")
    cli.ok(work, "registry", "list", "--destination", "base", out=f"old {URL}\nnew {URL}2\n")
    check(legacy.read_bytes() == saved, "legacy config is not rewritten")

    root = work / "wrapped-registry"
    make_package(root / "packages" / "wrapped" / "workflow", "wrapped")
    cli.ok(work, "registry", "index", "wrapped-registry", "--registry-url", URL, out="")
    index = json.loads((root / "registry-index.json").read_text())
    check(index["registry"] == {"id": "local", "url": URL}, "default registry id")
    row = index["packages"][0]
    check(row["directory"] == "packages/wrapped/workflow", "wrapper directory")
    check("archiveURL" not in row and "archiveSHA256" not in row, "no asset, no release fields")
    make_package(root / "packages" / "wrapped", "outer")
    saved = (root / "registry-index.json").read_bytes()
    cli.fails(work, "multiple package roots under wrapped", "registry", "index", "wrapped-registry")
    check((root / "registry-index.json").read_bytes() == saved, "ambiguity keeps the index")


def scopes(cli, work):
    """`--all` merges both scopes before the limit applies."""
    project = work / "project"
    for root, ident, name in ((project, "near", "zeta"), (cli.home, "far", "beta")):
        write(root / ".noko" / "workflow-packages" / "registries.json",
              compact({"registries": [{"id": ident, "url": URL, "localPath": "scoped"}]}))
        write(root / "scoped" / "registry-index.json",
              compact({"packages": [{"name": name, "directory": "."}]}))
    near, far = "zeta  -  near  -  -\n", "beta  -  far  -  -\n"
    hint = "Next: noko workflow package\n"
    cli.ok(project, "search", out=near + hint)
    cli.ok(project, "search", "--scope", "user", out=far + hint)
    cli.ok(project, "search", "--all", out=far + near + hint)
    cli.ok(project, "search", "--all", "--limit", "1", out=far + hint)
    cli.fails(project, "invalid limit", "search", "--limit", str(2 ** 64))


def main():
    if len(sys.argv) != 4 or not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("usage: cli.py DEBUG SPEED FAULT through .raven/raven builds run")
    debug, speed, fault = (str(Path(p).resolve()) if p else "" for p in sys.argv[1:])
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
    for binary in check_modes.given((debug, speed)):
        root = Path(tempfile.mkdtemp(prefix="pkg-archive.", dir=run_dir)).resolve()
        try:
            for name in ("home", "pack", "registry/project", "paths", "scopes/project", "scopes/home"):
                (root / name).mkdir(parents=True)
            cli = contracts.Runner(binary, root / "home")
            faulty = contracts.Runner(fault, root / "home")
            packing(cli, faulty, root / "pack")
            project = root / "registry" / "project"
            configuration(cli, project)
            row = indexing(cli, faulty, project)
            searching(cli, project, row)
            external(cli, project)
            destinations(cli, root / "paths")
            scopes(contracts.Runner(binary, root / "scopes" / "home"), root / "scopes")
        finally:
            shutil.rmtree(root)
    print(f"local package archive and index checks passed: {contracts.CHECKS}")


if __name__ == "__main__":
    main()
