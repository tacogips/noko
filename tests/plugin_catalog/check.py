"""Gate for installed nodes and HTTPS plugin download
(docs/migration/noko-plugin-catalog.md, section 9).

usage: check.py rules
       check.py inventory <package> <log of its complete odin test run>
       check.py run <consumer> <driver> <signer> <noko> <dir>
       check.py case <consumer> <driver> <signer> <noko> <dir> <name>...

Expected values are written by hand from the design. Archives are built by
Python's zipfile and tarfile, digests by hashlib, and the loopback servers on
127.0.0.1 record what was requested. Nothing outside <dir> is written and
nothing leaves the machine: the driver reaches a server through a grant and
every other name is answered by its injected resolver.
"""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import traceback
from urllib.parse import quote
import warnings
import zipfile
import zlib

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
sys.path.insert(0, str(ROOT / "scripts"))
import test_completion  # noqa: E402
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402

PROCESS_LIMIT = 1800
CATALOG, ASSETS = "catalog.plugin.test", "assets.plugin.test"
FILES, PRIVATE = "files.plugin.test", "private.plugin.test"
REGISTRY = "local-fixture"
INDEX_URL = f"https://{CATALOG}/index.json"
ARCHIVE_URL = f"https://{ASSETS}/pkg/acting.nokopkg"
SCRIPT = b'#!/bin/sh\nprintf "fixture\\n"\n'
BUILTINS = ["agent", "fail", "literal", "pass"]
STAMP = "2026-01-02T03:04:05Z"


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def private(path, data, mode=0o600):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.write_bytes(data.encode() if isinstance(data, str) else data)
    path.chmod(mode)


def snapshot(root):
    out = {}
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        data = path.read_bytes() if path.is_file() and not path.is_symlink() else None
        out[str(path.relative_to(root))] = (info.st_mode, data)
    return out


def manifest(plugin, ids=None):
    ids = [f"{plugin}/report"] if ids is None else ids
    return (f'id = "{plugin}"\nname = "Fixture"\nversion = "1.0.0"\n'
            f'[[actions]]\nname = "report"\nexecutable = "run.sh"\nworkflow_ids = {json.dumps(ids)}\n')


class Run:
    def __init__(self, consumer, driver, signer, noko, directory, servers=True):
        self.consumer, self.driver = Path(consumer).resolve(), Path(driver).resolve()
        self.signer, self.noko = Path(signer).resolve(), Path(noko).resolve()
        self.dir = Path(directory).resolve()
        self.dir.mkdir(parents=True, mode=0o700, exist_ok=False)
        self.pki = {}
        for name in (CATALOG, ASSETS, FILES) if servers else ():
            home = self.dir / ("pki-" + name)
            home.mkdir(mode=0o700)
            self.pki[name] = Pki.generate(home, domain=name)
        self.roots = [str(p.ca_pem) for p in self.pki.values()]
        self.key = self.sign(b"")[0]

    def sign(self, message):
        return subprocess.run([str(self.signer)], input=message, capture_output=True, check=True,
                              timeout=PROCESS_LIMIT).stdout.decode().split()


class Outcome:
    def __init__(self, code, out, err):
        lines = err.decode().splitlines(keepends=True)
        self.code, self.out = code, out.decode()
        self.dialed = [line.split()[1] for line in lines if line.startswith("dialed ")]
        self.err = "".join(line for line in lines if not line.startswith("dialed "))


class World:
    """One private HOME, working directory and configuration root."""

    def __init__(self, run, name):
        self.run = run
        self.dir = run.dir / name
        self.home, self.work, self.xdg, self.tmp = (self.dir / n for n in ("home", "work", "xdg", "tmp"))
        for path in (self.dir, self.home, self.work, self.xdg, self.tmp):
            path.mkdir(mode=0o700)
        self.calls = 0

    def env(self):
        return {"HOME": str(self.home), "XDG_CONFIG_HOME": str(self.xdg), "TMPDIR": str(self.tmp),
                "TMP": str(self.tmp), "TEMP": str(self.tmp), "XDG_STATE_HOME": str(self.tmp / "state"),
                "XDG_CACHE_HOME": str(self.tmp / "cache"), "PATH": "/usr/bin:/bin"}

    def process(self, argv):
        return subprocess.run([str(a) for a in argv], cwd=self.work, env=self.env(), stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=PROCESS_LIMIT)

    # `noko node list|search` through the library consumer.
    def query(self, scope="auto", registry=None, action="list"):
        extra = [registry] if registry else []
        done = self.process([self.run.consumer, action, scope, self.work, self.home, *extra])
        return done.returncode, done.stdout.decode()

    def rows(self, scope="auto", registry=None, action="list"):
        code, out = self.query(scope, registry, action)
        equal(code, 0, f"query {action} {scope}: {out}")
        return {line.split("\t")[0]: line.split("\t")[1:] for line in out.splitlines()}

    def refused(self, error, scope="auto", registry=None):
        equal(self.query(scope, registry), (1, f"error {error} rows=0\n"), f"refusal {error}")

    def config(self, url, registry=REGISTRY):
        private(self.xdg / "noko/config.toml",
                f'[plugin.catalog]\nurl = "{url}"\nregistry_id = "{registry}"\nkeys = ["ed25519:{self.run.key}"]\n')

    def driver(self, *args, servers=None, resolve=None):
        grants = [{"host": host, "port": server.port} for host, server in (servers or {}).items()]
        self.calls += 1
        path = self.dir / f"config-{self.calls}.json"
        path.write_text(json.dumps({"grants": grants, "roots": self.run.roots, "resolve": resolve or {}}))
        done = self.process([self.run.driver, path, *args])
        require(done.returncode != 70 and done.returncode >= 0, f"driver exit {done.returncode}: {done.stderr[-800:]!r}")
        return Outcome(done.returncode, done.stdout, done.stderr)

    def noko(self, *args):
        done = self.process([self.run.noko, *args])
        return done.returncode, done.stdout.decode(), done.stderr.decode()

    def store(self):
        return self.home / ".noko/plugins"

    def installed(self, plugin="acting"):
        return self.store() / "installed" / plugin

    def record(self):
        return json.loads((self.store() / "registry.json").read_text())["records"][0]


# Part A: stores and unpacked registries.

def record(plugin, root, text, enabled=True, kind="Installed", uri=None):
    return {"enabled": enabled, "id": plugin, "installed_at": STAMP, "manifest_digest": sha(text.encode()),
            "root_path": str(root), "source_kind": kind, "source_uri": uri or "file://" + quote(str(root)),
            "updated_at": STAMP}


def write_store(base, records, version=1):
    plugins = base / ".noko/plugins"
    plugins.mkdir(mode=0o700, parents=True, exist_ok=True)
    plugins.chmod(0o700)
    private(plugins / ".registry.lock", "")
    private(plugins / "registry.json", json.dumps({"records": records, "version": version}))
    return plugins


def single_store(world, text=None, digest_of=None):
    """A user store with the one installed plugin `acting`."""
    text = manifest("acting") if text is None else text
    root = world.store() / "installed/acting"
    private(root / "noko-plugin.toml", text)
    return write_store(world.home, [record("acting", root, text if digest_of is None else digest_of)])


def records(w):
    first = manifest("acting", ["acting/report", "acting/second"])
    root = w.store() / "installed/acting"
    private(root / "noko-plugin.toml", first)
    write_store(w.home, [record("acting", root, first),
                         record("asleep", w.store() / "installed/asleep", "none", enabled=False)])
    linked = w.dir / "linked"
    second = manifest("linked", ["linked/run"])
    private(linked / "noko-plugin.toml", second)
    write_store(w.work, [record("linked", linked, second, kind="Linked")])
    before = snapshot(w.dir)
    every = sorted(BUILTINS + ["acting/report", "acting/second", "linked/run"])
    rows = w.rows()
    equal(list(rows), every, "auto")
    for name in ("acting/report", "acting/second", "linked/run"):
        equal(rows[name], ["false", "false", "false", "true", "false", "Metadata"], name)
    equal(list(w.rows("user")), [i for i in every if i != "linked/run"], "user")
    equal(list(w.rows("project")), sorted(BUILTINS + ["linked/run"]), "project")
    equal(snapshot(w.dir), before, "a list changed a file")


def drifted(w):
    single_store(w)
    require("acting/report" in w.rows(), "the store is read")
    with (w.store() / "installed/acting/noko-plugin.toml").open("a") as out:
        out.write("# drift\n")
    w.refused("Invalid_Record")


def bad_records(w):
    single_store(w, manifest("other"))
    w.refused("Invalid_Record")
    single_store(w, "id = [\n")
    w.refused("Invalid_Record")
    single_store(w)
    (w.store() / "installed/acting/noko-plugin.toml").unlink()
    w.refused("Invalid_Record")


def data_only(w):
    single_store(w, 'id = "acting"\nname = "Data"\nversion = "1.0.0"\n[[actions]]\nname = "report"\n')
    equal(list(w.rows()), BUILTINS, "a data-only manifest adds nothing")


def stores(w):
    plugins = w.store()
    plugins.mkdir(mode=0o700, parents=True)
    plugins.chmod(0o700)
    private(plugins / ".registry.lock", "")
    equal(list(w.rows()), BUILTINS, "a store with only the lock is empty")


def bad_stores(w):
    plugins = single_store(w)
    index, lock = plugins / "registry.json", plugins / ".registry.lock"
    good = index.read_bytes()

    def check(label):
        equal(w.query(), (1, "error Invalid_Store rows=0\n"), label)
        equal(list(w.rows(action="search")), BUILTINS, label + ": search reads no store")

    plugins.chmod(0o755)
    check("directory mode")
    plugins.chmod(0o700)
    index.chmod(0o644)
    check("index mode")
    index.chmod(0o600)
    lock.unlink()
    check("no lock")
    target = w.dir / "lock"
    private(target, "")
    lock.symlink_to(target)
    check("linked lock")
    lock.unlink()
    private(lock, "")
    private(plugins / ".installed-transaction.json", "{}")
    check("journal")
    (plugins / ".installed-transaction.json").unlink()
    write_store(w.home, json.loads(good)["records"], version=2)
    check("version")
    outside = w.dir / "elsewhere/acting"
    private(outside / "noko-plugin.toml", manifest("acting"))
    write_store(w.home, [record("acting", outside, manifest("acting"))])
    check("root outside the store")
    index.write_bytes(good)
    require("acting/report" in w.rows(), "restore")


def unpacked_config(w):
    config = {"registries": [{"id": "r1", "url": "https://github.com/owner/repo", "localPath": "reg"}]}
    private(w.work / ".noko/workflow-packages/registries.json", json.dumps(config))
    return w.work / "reg/packages"


def declare(path, value):
    private(path, value if isinstance(value, str) else json.dumps(value))


def unpacked_fixture(w):
    packages = unpacked_config(w)
    declare(packages / "mail/noko-package.json",
            {"name": "mail", "version": "1.0.0", "kind": "workflow", "workflowDirectory": "flows",
             "workflow": "mail-flow"})
    declare(packages / "mail/flows/mail-flow/workflow.json", {"workflowId": "mail-send"})
    post = packages / "@acme/post/workflow"
    declare(post / "riela-package.json", {"name": "@acme/post", "workflowDirectory": "w/inferred-post"})
    declare(post / "w/inferred-post/workflow.json", {"id": "ignored-id"})
    declare(packages / "multi/noko-package.json",
            {"name": "multi", "version": "2.0.0", "workflowDirectory": "w",
             "workflows": ["a", "b/workflow.json"]})
    declare(packages / "multi/w/a/workflow.json", {"id": "multi-a"})
    declare(packages / "multi/w/b/workflow.json", {"workflowId": "multi-b"})
    declare(packages / "tool/noko-plugin.toml", manifest("tool"))
    declare(packages / ".hidden/noko-package.json", "{")
    declare(packages / "README.md", "not a package")


def unpacked(w):
    unpacked_fixture(w)
    before = snapshot(w.dir)
    rows = w.rows(registry="r1")
    equal(list(rows), sorted(BUILTINS + ["inferred-post", "mail-send", "multi-a", "multi-b"]), "unpacked")
    equal(rows["mail-send"], ["false", "false", "false", "false", "true", "Metadata"], "source")
    equal(snapshot(w.dir), before, "a list changed a file")


def one_package(packages, manifests=("noko-package.json",), name="mail", directory="flows",
                workflows=("a",), definitions=None):
    value = {"name": name, "version": "1.0.0", "workflowDirectory": directory, "workflows": list(workflows)}
    for file in manifests:
        declare(packages / "mail" / file, value)
    for folder, definition in (definitions or {"a": {"id": "mail-a"}}).items():
        declare(packages / "mail/flows" / folder / "workflow.json", definition)


def bad_packages(w):
    packages = unpacked_config(w)
    package = packages / "mail"

    def clear():
        for path in sorted(packages.rglob("*"), reverse=True):
            path.rmdir() if path.is_dir() and not path.is_symlink() else path.unlink()

    one_package(packages)
    require("mail-a" in w.rows(registry="r1"), "the base package is good")
    cases = {
        "both manifests": dict(manifests=("noko-package.json", "riela-package.json")),
        "missing definition": dict(workflows=("gone",)),
        "parent directory": dict(directory="../x"),
        "bad name": dict(name="Bad Name"),
        "same ID twice": dict(workflows=("a", "b"), definitions={"a": {"id": "x"}, "b": {"id": "x"}}),
        "id and workflowId": dict(definitions={"a": {"id": "x", "workflowId": "x"}}),
    }
    for label, options in cases.items():
        clear()
        one_package(packages, **options)
        equal(w.query(registry="r1"), (1, "error Invalid_Package rows=0\n"), label)
    clear()
    one_package(packages)
    declare(package / "workflow/noko-plugin.toml", manifest("mail"))
    equal(w.query(registry="r1"), (1, "error Invalid_Package rows=0\n"), "direct and wrapped root")
    clear()
    one_package(packages)
    package.rename(w.dir / "outside")
    package.symlink_to(w.dir / "outside")
    w.refused("Unsafe_Path", registry="r1")


# Part B: signed downloads.

def zip_of(entries, method=zipfile.ZIP_STORED):
    """entries are (name, data, Unix mode with its file type)."""
    out = io.BytesIO()
    with warnings.catch_warnings(), zipfile.ZipFile(out, "w") as archive:
        warnings.simplefilter("ignore")
        for name, data, mode in entries:
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.external_attr = mode << 16
            info.compress_type = zipfile.ZIP_STORED if name.endswith("/") else method
            archive.writestr(info, data)
    return out.getvalue()


def plugin_entries(text, script=SCRIPT, prefix=""):
    return [(prefix + "noko-plugin.toml", text.encode(), 0o100600), (prefix + "run.sh", script, 0o100700)]


def tar_of(text):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for name, data, mode in plugin_entries(text):
            info = tarfile.TarInfo(name)
            info.size, info.mode = len(data), mode & 0o777
            archive.addfile(info, io.BytesIO(data))
    return out.getvalue()


def index_of(run, archive, text, plugin="acting", registry=REGISTRY, url=ARCHIVE_URL):
    manifest_pin, archive_pin = "sha256:" + sha(text.encode()), "sha256:" + sha(archive)
    message = "\n".join(["noko-plugin-release-v1", registry, plugin, "1.0.0", "any",
                         manifest_pin, archive_pin, "5"]) + "\n"
    key, signature = run.sign(message.encode())
    return json.dumps({"registry": {"id": registry}, "packages": [{
        "name": plugin, "directory": plugin, "archiveURL": url, "archiveSHA256": archive_pin,
        "pluginRelease": {
            "registryId": registry, "pluginId": plugin, "version": "1.0.0", "target": "any",
            "manifestSHA256": manifest_pin, "archiveSHA256": archive_pin, "catalogSerial": 5, "manifest": text,
            "signatures": [{"keyId": sha(bytes.fromhex(key)), "algorithm": "ed25519", "signature": signature}],
        },
    }]}).encode()


def routes(table):
    return lambda request: table.get(request["path"], reply(404))


def moved(location):
    return reply(302, headers=[("Location", location)])


class Hosts:
    """TLS servers for the named hosts, each with a path table."""

    def __init__(self, run, tables, leaf="good"):
        self.servers = {host: Server(*run.pki[host].leaves[leaf], script=routes(table))
                        for host, table in tables.items()}

    def __enter__(self):
        return self.servers

    def __exit__(self, *_):
        for server in self.servers.values():
            server.close()


def download(w, tables, *args, resolve=None, leaf="good"):
    with Hosts(w.run, tables, leaf) as servers:
        got = w.driver("download", "acting", *args, servers=servers, resolve=resolve)
        return got, {host: list(server.requests) for host, server in servers.items()}


def published(w, archive, text=None, **options):
    """The two usual hosts: the index and its archive."""
    text = manifest("acting") if text is None else text
    return {CATALOG: {"/index.json": reply(200, index_of(w.run, archive, text, **options))},
            ASSETS: {"/pkg/acting.nokopkg": reply(200, archive)}}


def nothing_installed(w, got, message):
    equal((got.code, got.err), (1, message + "\n"), message)
    require(not (w.home / ".noko").exists(), "a refusal wrote a store: " + message)


def journey(w):
    w.config(INDEX_URL)
    text = manifest("acting")
    archive = zip_of(plugin_entries(text))
    tables = published(w, archive)
    got, _ = download(w, tables, "--dry-run")
    equal((got.code, got.out, got.err),
          (0, f"acting\t1.0.0\tsha256:{sha(archive)}\tsha256:{sha(text.encode())}\n", ""), "dry run")
    require(not (w.home / ".noko").exists(), "a dry run wrote a store")
    got, requests = download(w, tables)
    equal((got.code, got.err), (0, ""), "download")
    equal(w.record()["source_uri"], ARCHIVE_URL, "published address")
    equal(json.loads((w.store() / "catalog-serials.json").read_text()), {REGISTRY: 5}, "serial")
    for host, seen in requests.items():
        equal(len(seen), 1, host)
        names = {k.lower() for request in seen for k, _ in request["headers"]}
        require(not names & {"authorization", "cookie"}, f"a credential was sent to {host}")
    code, out, err = w.noko("node", "list")
    equal((code, err), (0, ""), "node list")
    require("acting/report" in out.splitlines(), out)


def formats(run, w):
    text = manifest("acting")
    folder = "acting-1.0.0/"
    archives = {
        "deflated": zip_of(plugin_entries(text), zipfile.ZIP_DEFLATED),
        "folder": zip_of([(folder, b"", 0o040700), *plugin_entries(text, prefix=folder)]),
        "ustar": tar_of(text),
    }
    for label, archive in archives.items():
        world = World(run, "formats-" + label)
        world.config(INDEX_URL)
        got, _ = download(world, published(world, archive))
        equal((got.code, got.err), (0, ""), label)
        script = world.installed() / "run.sh"
        equal((script.read_bytes(), script.stat().st_mode & 0o777), (SCRIPT, 0o700), label)


def archive_redirect(w):
    w.config(INDEX_URL)
    archive = zip_of(plugin_entries(manifest("acting")))
    tables = published(w, archive)
    tables[ASSETS] = {"/pkg/acting.nokopkg": moved(f"https://{FILES}/blob")}
    tables[FILES] = {"/blob": reply(200, archive)}
    got, requests = download(w, tables)
    equal((got.code, got.err), (0, ""), "redirected archive")
    equal([len(requests[host]) for host in (CATALOG, ASSETS, FILES)], [1, 1, 1], "one request each")
    equal(w.record()["source_uri"], ARCHIVE_URL, "published address")


def redirect_private(w):
    w.config(INDEX_URL)
    tables = published(w, zip_of(plugin_entries(manifest("acting"))))
    tables[ASSETS] = {"/pkg/acting.nokopkg": moved(f"https://{PRIVATE}/x")}
    got, _ = download(w, tables, resolve={PRIVATE: ["127.0.0.1"]})
    nothing_installed(w, got, "plugin archive request failed: address refused")
    equal(len(got.dialed), 2, f"only the granted connections: {got.dialed}")


def index_redirect(w):
    w.config(INDEX_URL)
    archive = zip_of(plugin_entries(manifest("acting")))
    tables = published(w, archive)
    index = tables[CATALOG]["/index.json"]
    tables[CATALOG] = {"/index.json": moved(f"https://{ASSETS}/index.json")}
    tables[ASSETS]["/index.json"] = index
    got, requests = download(w, tables)
    nothing_installed(w, got, "plugin catalog request failed: HTTP 302")
    equal(requests[ASSETS], [], "no request at the redirect target")


def tampered_archive(w):
    w.config(INDEX_URL)
    text = manifest("acting")
    tables = published(w, zip_of(plugin_entries(text)))
    tables[ASSETS] = {"/pkg/acting.nokopkg": reply(200, zip_of(plugin_entries(text, b"#!/bin/sh\nexit 1\n")))}
    got, _ = download(w, tables)
    nothing_installed(w, got, "archive digest mismatch")


def bad_addresses(w):
    tables = {CATALOG: {}}
    for url in (f"http://{CATALOG}/index.json", "https://127.0.0.1/i", f"https://{CATALOG}:8443/i",
                f"https://user@{CATALOG}/i", f"https://{CATALOG}/i#part"):
        w.config(url)
        got, requests = download(w, tables)
        nothing_installed(w, got, "invalid plugin catalog endpoint")
        equal((got.dialed, requests[CATALOG]), ([], []), url)
    w.config(INDEX_URL)
    archive = zip_of(plugin_entries(manifest("acting")))
    got, requests = download(w, published(w, archive, url="http://127.0.0.1:1/a"))
    nothing_installed(w, got, "invalid release archive address")
    equal((len(got.dialed), len(requests[CATALOG]), len(requests[ASSETS])), (1, 1, 0), "only the index")


def patched(archive, local, central, value):
    """Overwrite one field of run.sh in its local and its central header."""
    out = bytearray(archive)
    with zipfile.ZipFile(io.BytesIO(archive)) as opened:
        start = opened.getinfo("run.sh").header_offset
    directory = out.rfind(b"PK\x01\x02")
    require(out[directory + 46:directory + 52] == b"run.sh", "run.sh is the last entry")
    out[start + local:start + local + len(value)] = value
    out[directory + central:directory + central + len(value)] = value
    return bytes(out)


def bad_archives(run, w):
    text = manifest("acting")
    entries = plugin_entries(text)
    good = zip_of(entries)
    wrong_crc = (zlib.crc32(SCRIPT) ^ 1).to_bytes(4, "little")
    archives = {
        "parent": zip_of([*entries, ("../x", b"x", 0o100600)]),
        "link": zip_of([*entries, ("alias", b"run.sh", 0o120777)]),
        "twice": zip_of([*entries, ("run.sh", SCRIPT, 0o100700)]),
        "crc": patched(good, 14, 16, wrong_crc),
        "encrypted": patched(good, 6, 8, (1).to_bytes(2, "little")),
        "trailing": good + b"x",
    }
    for label, archive in archives.items():
        world = World(run, "bad-" + label)
        world.config(INDEX_URL)
        got, _ = download(world, published(world, archive))
        nothing_installed(world, got, "plugin archive is invalid")


def sizes(w):
    w.config(INDEX_URL)
    got, _ = download(w, {CATALOG: {"/index.json": reply(200, b" " * (4 * 1024 * 1024 + 1))}})
    nothing_installed(w, got, "plugin catalog request failed: too large")
    tables = published(w, zip_of(plugin_entries(manifest("acting"))))
    tables[ASSETS] = {"/pkg/acting.nokopkg": reply(200, bytes(16 * 1024 * 1024 + 1))}
    got, _ = download(w, tables)
    nothing_installed(w, got, "plugin archive request failed: too large")


def answers(w):
    w.config(INDEX_URL)
    got, _ = download(w, {CATALOG: {}})
    nothing_installed(w, got, "plugin catalog request failed: HTTP 404")
    got, _ = download(w, published(w, zip_of(plugin_entries(manifest("acting")))), leaf="unknown_ca")
    nothing_installed(w, got, "plugin catalog request failed: certificate validation failed")


def trust(run, w):
    for label, plugin, registry, message in (("official", "acting", "default", "no trusted signature"),
                                             ("reserved", "gmail", REGISTRY, "registry identity mismatch")):
        world = World(run, "trust-" + label)
        world.config(INDEX_URL, registry)
        text = manifest(plugin)
        archive = zip_of(plugin_entries(text))
        tables = published(world, archive, text, plugin=plugin, registry=registry)
        with Hosts(run, tables) as servers:
            got = world.driver("download", plugin, servers=servers)
        nothing_installed(world, got, message)


# The shipped command.

class Loopback(http.server.ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), LoopbackHandler)
        self.objects, self.requests = {}, []

    def url(self, name):
        return f"http://127.0.0.1:{self.server_address[1]}/{name}"


class LoopbackHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        self.server.requests.append(self.path)
        body = self.server.objects.get(self.path)
        self.send_response(200 if body is not None else 404)
        body = body or b""
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def log_message(self, *args):
        pass


def loopback_origin(w):
    text = manifest("acting")
    archive = zip_of(plugin_entries(text))
    address = "https://published.example.test/pkg/a.nokopkg?x=1"
    server = Loopback()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        server.objects["/index.json"] = index_of(w.run, archive, text, url=address)
        server.objects["/pkg/a.nokopkg?x=1"] = archive
        w.config(server.url("index.json"))
        code, out, err = w.noko("plugin", "download", "acting")
        equal((code, err), (0, ""), f"download {out}")
        equal(server.requests, ["/index.json", "/pkg/a.nokopkg?x=1"], "served by the catalog origin")
        equal(w.record()["source_uri"], address, "published address")
    finally:
        server.shutdown()
        server.server_close()
        thread.join(10)


def shipped(w):
    unpacked_fixture(w)
    equal(w.noko("node", "list", "mail", "--registry", "r1"), (0, "mail-send\n", ""), "unpacked")
    declare(w.work / "reg/packages/mail/riela-package.json", "{}")
    equal(w.noko("node", "list", "--registry", "r1"),
          (1, "", "noko node: invalid package in an unpacked registry\n"), "bad package")
    plugins = w.store()
    plugins.mkdir(mode=0o700, parents=True)
    private(plugins / ".registry.lock", "")
    plugins.chmod(0o755)
    equal(w.noko("node", "list"), (1, "", "noko node: the installed plugin store is unsafe or invalid\n"), "bad store")
    plugins.chmod(0o700)
    w.config("https://127.0.0.1/")
    code, out, err = w.noko("plugin", "download", "acting")
    equal((code, out, err), (1, "", "invalid plugin catalog endpoint\n"), "literal address")


LIST_CASES = [records, drifted, bad_records, data_only, stores, bad_stores, unpacked, bad_packages]
DOWNLOAD_CASES = [journey, formats, archive_redirect, redirect_private, index_redirect, tampered_archive,
                  bad_addresses, bad_archives, sizes, answers, trust]
COMMAND_CASES = [loopback_origin, shipped]
# These make one private world per variant.
MANY_WORLDS = {formats, bad_archives, trust}


WORKERS = 3


def case_executor():
    return ThreadPoolExecutor(max_workers=WORKERS)


def drain(futures):
    results, errors = {}, {}
    for name, future in futures:
        try:
            results[name] = future.result()
        except Exception:
            errors[name] = traceback.format_exc()
    return results, errors


def submit_cases(executor, run, cases, *, leaf=None):
    def one(case):
        start = time.monotonic()
        outcome = "FAIL"
        try:
            world = World(run, case.__name__)
            case(run, world) if case in MANY_WORLDS else case(world)
            outcome = "ok  "
        finally:
            print(f"{outcome} {case.__name__} {time.monotonic() - start:.1f}s", flush=True)

    return [(case.__name__, executor.submit(leaf or one, case)) for case in cases]


def run_cases(executor, run, cases):
    """Return failed cases in plan order after collecting every leaf."""
    _, errors = drain(submit_cases(executor, run, cases))
    return errors


# The complete native suites by name, kept apart from the sources. A test that
# is added, dropped or renamed is changed here on purpose.
SUITES = {
    "pluginexec": """
        launch_refuses_each_failed_fact acquisition_refuses_rollback_and_hooks manifest_is_strict
        denials_cover_flagged_subcommands arguments_stop_at_the_terminator tiers_and_protected_directories
        release_needs_the_enrolled_signature official_names_are_reserved
        step_ids_match_by_action_package_and_workflow_id the_timeout_is_the_shorter_one
        a_step_refuses_scopes_backends_and_long_arguments the_target_digest_changes_with_every_field
        a_serial_intent_round_trips_and_refuses_damage
        recovery_advances_only_a_confirmed_matching_publication
        a_lost_allocation_refuses_the_whole_document arguments_are_parsed_without_allocating
    """,
    "pluginexec/local": """
        archive_addresses_follow_the_catalog zip_bounds_are_checked
        install_lists_launches_and_refuses_duplicates drifted_executable_is_refused_before_launch
        project_catalog_and_unconfigured_download_refuse publication_faults_keep_what_the_index_names
        incomplete_lookup_neither_fetches_nor_launches
        tree_digest_matches_a_fixed_vector_without_copying_contents
        an_install_that_cannot_prepare_changes_nothing
        a_serial_that_is_not_recorded_is_named_after_the_publication
        the_watermark_keeps_every_registry_and_never_falls
        every_listed_and_offered_manifest_is_released
        fixture_setup_fails_closed an_unprepared_serial_path_is_not_read_as_absent
        only_genuine_absence_starts_an_empty_watermark
        a_failed_serial_preflight_fetches_and_publishes_nothing
        the_in_memory_fixture_never_reaches_transport
        a_failed_lookup_of_the_locked_root_is_not_an_empty_store
        holder_interference_stays_in_the_fixture debris_removal_waits_for_every_prepared_path
        an_incomplete_source_tree_is_never_installed a_serial_that_cannot_be_staged_installs_nothing
        a_substituted_serial_stage_is_never_published
        a_serial_lost_after_publication_keeps_the_plugin
        a_serial_capture_never_replaces_its_destination
        a_foreign_file_at_a_stage_is_never_removed
        a_lost_release_name_stops_the_discovery
        resolve_reads_two_stores_and_creates_nothing resolve_refuses_every_drift
        resolve_refuses_what_a_step_cannot_confine resolve_releases_all_when_memory_fails
        a_cut_install_is_reconciled_from_what_was_published
        recovery_keeps_what_it_cannot_confirm
        concurrent_launches_keep_their_own_input launches_of_one_process_keep_their_own_copy standard_input_is_whole_or_refused
        a_child_without_its_input_never_runs a_plugin_child_inherits_no_high_descriptor
        an_interrupted_wait_still_reaps a_child_is_given_every_argument_or_nothing
        a_lost_argument_list_acquires_and_launches_nothing
        a_request_needs_no_allocation_to_be_parsed a_lost_executable_read_is_not_drift
        a_cut_acquisition_is_reconciled_before_the_next_decides
        a_reconciliation_holds_one_record_at_a_time
        a_plugin_child_that_cannot_close_a_descriptor_never_runs
        a_signed_action_is_prepared_before_it_is_acquired
        a_user_store_replaced_by_a_link_is_not_followed
        a_publication_in_the_other_scope_is_seen_before_this_one
        a_missing_project_with_a_pending_install_is_not_made
        a_private_copy_is_removed_without_allocation
    """,
    "nodecatalog": """
        test_builtins_are_the_executable_kinds test_query_is_literal_contiguous_bytes
        test_rows_are_ordered_distinct_and_merged test_id_bounds test_row_bound
        test_package_guard_and_first_package_wins test_package_bound_and_invalid_package_id
        test_store_and_record_decisions test_refusal_is_sticky_and_drops_rows
        test_every_allocation_failure_rolls_back
    """,
}
TEST_DECLARATION = re.compile(r"^@\(test\)\s*\n(?:@\([^)\n]*\)\s*\n)*(\w+)\s*::\s*proc", re.M)


def declared_tests(directory):
    """Names of the tests of one package directory, subpackages excluded."""
    return [name for path in sorted(directory.glob("*_test.odin"))
            for name in TEST_DECLARATION.findall(path.read_text())]


def check_inventory(package, directory, log):
    names = SUITES[package].split()
    equal(sorted(declared_tests(directory)), sorted(names), f"tests declared by {package}")
    # The exit status is judged by the task, which stops before this on a failed run.
    found = test_completion.problem(log, len(names), 0)
    require(found is None, f"{package}: {found}")


def inventory_controls():
    """A wrong suite is refused: one missing, one renamed, a failed or short run."""
    names = SUITES["nodecatalog"].split()
    good = f"Finished {len(names)} tests in 1ms. All tests were successful."
    with tempfile.TemporaryDirectory() as scratch:
        directory = Path(scratch)

        def refused(declared, log, what):
            (directory / "catalog_test.odin").write_text(
                "".join(f"@(test)\n{name} :: proc(t: ^testing.T) {{}}\n" for name in declared))
            try:
                check_inventory("nodecatalog", directory, log)
            except AssertionError:
                return
            raise AssertionError(f"inventory accepted {what}")

        (directory / "catalog_test.odin").write_text(
            "".join(f"@(test)\n{name} :: proc(t: ^testing.T) {{}}\n" for name in names))
        check_inventory("nodecatalog", directory, good)
        refused(names[1:], good, "a missing test")
        refused(names[1:] + ["test_another"], good, "a substituted name")
        refused(names, f"Finished {len(names)} tests in 1ms. 1 test failed.", "a failed run")
        refused(names, f"Finished {len(names) - 1} tests in 1ms. All tests were successful.", "a short run")
        # The count of a failed run and the success of a shorter one.
        refused(names, f"Finished {len(names)} tests in 1ms. 1 test failed.\n"
                f"Finished {len(names) - 1} tests in 1ms. All tests were successful.\n", "a split verdict")
        refused(names, f'note: "{good}"\n', "a quoted report")
        refused(names, f"{good}\n{good}\n", "a repeated report")
        check_inventory("nodecatalog", directory,
                        f"log\n{good.replace('successful.', chr(27) + '[32msuccessful.' + chr(27) + '[0m')}\n")


def rules():
    def sources(directory):
        return sorted((ROOT / directory).rglob("*.odin"))

    named = [p.name for p in sources("odin/pluginexec") if "Test_Setup" in p.read_text()]
    equal(named, ["types.odin"], "Test_Setup in pluginexec")
    equal([p.name for p in sources("odin/cmd") if not p.name.endswith("_test.odin") and "Test_Setup" in p.read_text()],
          [], "Test_Setup in a command")
    callers = [p for p in sources("odin/cmd/noko") if "pluginexec/local" in p.read_text()]
    require(callers, "no command calls pluginexec")
    for path in callers:
        require(not re.search(r"\btransport\s*=(?!=)", path.read_text()), f"{path.name} fills the test transport")
    performs = {p.name: len(re.findall(r"\bhttp\.perform", p.read_text())) for p in sources("odin/pluginexec/local")}
    equal({k: v for k, v in performs.items() if v}, {"catalog_darwin.odin": 1}, "plain client calls")
    inventory_controls()
    print("source rules hold", flush=True)


def main():
    mode, *args = sys.argv[1:]
    if mode == "rules":
        rules()
        return
    if mode == "inventory":
        package, log = args
        check_inventory(package, ROOT / "odin" / package, Path(log).read_text())
        print(f"{package}: every named test ran")
        return
    consumer, driver, signer, noko, directory, *names = args
    run = Run(consumer, driver, signer, noko, directory)
    cases = [f for f in LIST_CASES + DOWNLOAD_CASES + COMMAND_CASES if not names or f.__name__ in names]
    with case_executor() as executor:
        failed = run_cases(executor, run, cases)
    for name, error in failed.items():
        print(f"--- {name}\n{error}")
    print(f"{len(cases) - len(failed)} of {len(cases)} cases passed")
    sys.exit(1 if failed or not cases else 0)


if __name__ == "__main__":
    main()
