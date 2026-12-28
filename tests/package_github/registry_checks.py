"""Recorded TLS exchanges for the selected registry consumers."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from threading import Event

from check import Pki, Server, compact, equal, inventory, package_files, reply, require, write

RAW = "raw.githubusercontent.com"
SITE = "github.com"
ASSETS = "release-assets.githubusercontent.com"
GRANT = "--authorize-registry"
RAW_PATH = "/owner/repo/release/one/registry-index.json"
SECOND_PATH = "/owner/other/main/registry-index.json"
RELEASE_PATH = "/owner/repo/releases/download/1.0.0/demo-1.0.0.nokopkg"


class Fixture:
    def __init__(self, root, driver, noko, stack):
        self.project = root / "project"
        self.home = root / "home"
        self.tmp = root / "tmp"
        for path in (self.project, self.home, self.tmp, self.home / ".noko"):
            path.mkdir(parents=True, mode=0o700)
        self.config = self.project / ".noko/workflow-packages/registries.json"
        self.rows = [{"id": "main", "url": f"https://{SITE}/owner/repo", "defaultBranch": "release/one"},
                     {"id": "second", "url": f"https://{SITE}/owner/other"}]
        self.cache = self.home / ".noko/registries/main/registry-index.json"
        self.lockfile = self.project / "noko-lock.json"
        self.store = self.project / ".noko/packages"
        self.db = self.home / ".noko/noko.db"
        self.driver, self.noko = driver, noko
        self.mounts, self.responses, self.certs = {}, {}, []
        self.explicit_asset_port = False
        for server in (RAW, SITE, ASSETS):
            pki_root = root / server
            pki_root.mkdir(mode=0o700)
            pki = Pki.generate(pki_root, domain=server)
            self.certs.append(str(pki.ca_pem))
            self.mounts[server] = stack.enter_context(Server(
                *pki.leaves["good"], script=lambda req, origin=server: self.answer(origin, req)))
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(self.tmp),
                    "TMP": str(self.tmp), "TEMP": str(self.tmp)}
        self.service = root / "fixture.json"
        write(self.config, compact({"registries": self.rows}))

    def answer(self, origin, request):
        response = self.responses.get((origin, request["path"]), reply(404))
        return response(request) if callable(response) else response

    def run(self, *args, production=False, fault="", race_from="", race_to=""):
        self.service.write_text(compact({
            "cwd": str(self.project), "home": str(self.home), "roots": self.certs,
            "grants": [{"host": host, "port": server.port} for host, server in self.mounts.items()],
            "fault": fault, "race_from": str(race_from), "race_to": str(race_to),
        }))
        command = [self.noko] if production else [self.driver, self.service]
        completed = subprocess.run([*command, *args], cwd=self.project, env=self.env, capture_output=True,
                                   stdin=subprocess.DEVNULL, text=True, timeout=90)
        log = completed.stderr.splitlines()
        require(not any(line.startswith("fixture resolved ") for line in log), (args, log))
        dials = [line for line in log if line.startswith("dialed ")]
        err = "\n".join(line for line in log if not line.startswith("dialed "))
        return completed.returncode, completed.stdout, err, dials

    def expect(self, requests, *args, code=0, production=False, **options):
        prior = {host: (len(server.requests), server.connections) for host, server in self.mounts.items()}
        result = self.run(*args, production=production, **options)
        for host, server in self.mounts.items():
            at, connected = prior[host]
            expected = [path for origin, path in requests if origin == host]
            actual = server.requests[at:]
            equal([r["path"] for r in actual], expected, (args, host))
            equal(server.connections - connected, len(expected), (args, host, "connections"))
            for request in actual:
                equal(request["method"], "GET", request)
                equal(request["body"], b"", request)
                headers = {name.lower(): value for name, value in request["headers"]}
                authority = f"{host}:443" if host == ASSETS and self.explicit_asset_port else host
                equal(headers.get("host"), authority, request)
                require(not headers.keys() & {"authorization", "proxy-authorization", "cookie", "accept-encoding"},
                        request)
        equal((result[0], len(result[3])), (code, len(requests)), (args, result))
        return result[1], result[2]

    def record(self, name="demo", version="1.0.0", wire=None):
        row = {"name": name, "version": version, "directory": f"packages/{name}", "workflowIds": [name]}
        if wire is not None:
            row["archiveURL"] = f"https://{SITE}/owner/repo/releases/download/{version}/{name}-{version}.nokopkg"
            row["archiveSHA256"] = hashlib.sha256(wire).hexdigest().upper()
        return row

    def body(self, *rows):
        return compact({"packages": rows}).encode()

    def stable(self):
        return (self.lockfile.read_bytes() if self.lockfile.exists() else None,
                inventory(self.store) if self.store.exists() else None,
                self.db.read_bytes() if self.db.exists() else None)


def omitted_grant(f):
    command = ("package", "search", "demo", "--registry", "main", "--refresh")
    f.responses[RAW, RAW_PATH] = reply(200, f.body(f.record()))
    f.expect([], *command, code=1)
    require(not f.cache.exists(), "offline consumer created index")


def stale_index(f):
    f.responses[RAW, RAW_PATH] = reply(200, f.body(f.record("new-index")))
    original = f.body(f.record("original"))
    f.cache.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    f.cache.parent.parent.chmod(0o700)
    write(f.cache, original, 0o600)
    moved = f.cache.parent.with_name("moved")
    f.expect([(RAW, RAW_PATH)], "package", "search", "--registry", "main", "--refresh", GRANT,
             code=1, fault="replace", race_from=f.cache.parent, race_to=moved)
    equal((moved / f.cache.name).read_bytes(), original, "detached directory not written")
    require(not f.cache.exists(), "stale completion published")
    moved.rename(f.cache.parent)


def package_reads(f):
    readonly = ("package", "search", "demo", "--registry", "main")
    f.expect([], *readonly, "--refresh", code=1, production=True)
    omitted_grant(f)
    f.expect([], *readonly, GRANT, code=1)
    f.expect([], *readonly, "--refresh", GRANT + "=true", code=2)
    f.expect([], *readonly, "--refresh", GRANT, GRANT, code=2)
    f.expect([], *readonly, "--refresh", "--limit", "-1", GRANT, code=2)
    f.expect([], "package", "search", "--refresh", "--registry", "unknown", GRANT, code=1)
    f.expect([], *readonly, "--refresh", GRANT, "--all", code=1)
    original = f.body(f.record())
    f.responses[RAW, RAW_PATH] = reply(200, original)
    out, err = f.expect([(RAW, RAW_PATH)], *readonly, "--refresh", GRANT)
    require("demo" in out and not err, (out, err))
    equal(f.cache.read_bytes(), original, "published index")
    equal(f.cache.stat().st_mode & 0o777, 0o600, "index permissions")
    f.expect([], *readonly, production=True)
    f.responses[RAW, SECOND_PATH] = reply(200, f.body(f.record("other")))
    out, _ = f.expect([(RAW, SECOND_PATH)], "workflow", "package", "search", "other",
                      "--registry", "second", "--refresh", GRANT)
    require("other" in out, out)
    equal(f.cache.read_bytes(), original, "unchanged other registry")
    write(f.home / ".noko/workflow-packages/registries.json", f.config.read_text())
    f.expect([(RAW, RAW_PATH)], *readonly, "--refresh", GRANT, "--all")
    write(f.home / ".noko/workflow-packages/registries.json", compact({"registries": [
        {**f.rows[0], "defaultBranch": "different"}]}))
    f.expect([], *readonly, "--refresh", GRANT, "--all", code=1)

    for response in (reply(302, headers=[("Location", f"https://{RAW}{SECOND_PATH}")]), reply(206, original),
                     reply(200, original, headers=[("Content-Range", "bytes 0-2/80")]),
                     reply(200, original, cut_after=4),
                     reply(200, b"{"), reply(200, f.body({"name": "oops", "directory": "../x"})),
                     reply(200, original, headers=[("Content-Length", "1")])):
        f.responses[RAW, RAW_PATH] = response
        f.expect([(RAW, RAW_PATH)], *readonly, "--refresh", GRANT, code=1)
        equal(f.cache.read_bytes(), original, "refused index retained")
    f.responses[RAW, RAW_PATH] = reply(200, f.body(f.record("changed")))
    for fault in ("before", "mid-body", "precommit"):
        expected = [] if fault == "before" else [(RAW, RAW_PATH)]
        f.expect(expected, *readonly, "--refresh", GRANT, code=1, fault=fault)
        equal(f.cache.read_bytes(), original, "cancelled index retained")
    stale_index(f)
    original = f.cache.read_bytes()
    changed = f.body(f.record("changed"))
    f.responses[RAW, RAW_PATH] = reply(200, changed)
    f.expect([(RAW, RAW_PATH)], *readonly, "--refresh", GRANT, code=74, fault="before-rename")
    equal(f.cache.read_bytes(), original, "interruption before rename")
    abandoned = list(f.cache.parent.glob(".registry-index-*"))
    equal(len(abandoned), 1, "private interrupted stage")
    equal(abandoned[0].stat().st_mode & 0o777, 0o600, "interrupted stage permissions")
    f.expect([], "package", "search", "original", "--registry", "main", production=True)
    f.expect([(RAW, RAW_PATH)], *readonly, "--refresh", GRANT, code=74, fault="after-rename")
    equal(f.cache.read_bytes(), changed, "interruption after rename")
    f.expect([], "package", "search", "changed", "--registry", "main", production=True)

    next_index = f.body(f.record("next"))
    f.responses[RAW, RAW_PATH] = reply(200, next_index)
    _, err = f.expect([(RAW, RAW_PATH)], *readonly, "--refresh", GRANT, code=1, fault="parent-sync")
    require("uncertain durability" in err, err)
    equal(f.cache.read_bytes(), next_index, "whole index after sync failure")
    equal(list(f.cache.parent.glob(".registry-index-*")), abandoned, "foreign stage untouched")
    abandoned[0].unlink()
    f.cache.parent.chmod(0o755)
    f.expect([], *readonly, "--refresh", GRANT, code=1)
    f.cache.parent.chmod(0o700)
    require(not list(f.cache.parent.glob(".registry-index-*")), "index stage leaked")
    outside = f.tmp / "outside-index"
    f.cache.rename(outside)
    f.cache.symlink_to(outside)
    f.expect([], *readonly, "--refresh", GRANT, code=1)
    equal(outside.read_bytes(), next_index, "index symlink target unchanged")
    f.cache.unlink()
    outside.rename(f.cache)

    arrived, resume = Event(), Event()

    def delayed(_):
        arrived.set()
        return reply(200, next_index) if resume.wait(20) else reply(500)

    f.responses[RAW, RAW_PATH] = delayed
    with ThreadPoolExecutor(max_workers=1) as pool:
        first = pool.submit(f.expect, [(RAW, RAW_PATH)], *readonly, "--refresh", GRANT)
        try:
            require(arrived.wait(10), "first registry request did not reach the barrier")
            _, err = f.expect([], *readonly, "--refresh", GRANT, code=1)
            require("busy or unsafe" in err, err)
        finally:
            resume.set()
        first.result()


def archive(f, name="demo", version="1.0.0", dependencies=()):
    files, digest = package_files(name, version, dependencies=dependencies)
    key = f"{name}-{version}" + ("-dependencies" if dependencies else "")
    root = f.tmp / f"source-{key}"
    for path, _, data in files:
        write(root / path, data)
    packed = f.tmp / f"{key}.nokopkg"
    f.expect([], "package", "pack", str(root), "--destination", str(packed), production=True)
    return packed.read_bytes(), digest


def alternate_wire(f, wire, digest):
    # Toggle the first central entry's standard ZIP text-file attribute. Both
    # archives have the same local records, executable bits and file contents.
    require(wire[-22:-18] == b"PK\x05\x06" and wire[-2:] == b"\x00\x00", "classic ZIP end record")
    central = int.from_bytes(wire[-6:-2], "little")
    require(wire[central:central + 4] == b"PK\x01\x02", "ZIP central record")
    changed = bytearray(wire)
    changed[central + 36] ^= 1
    raw = bytes(changed)
    require(raw != wire, "alternate wire encoding")
    path = f.tmp / "alternate.nokopkg"
    write(path, raw)
    out, err = f.expect([], "package", "validate", str(path), "--output", "json", production=True)
    require(not err and json.loads(out)["digest"] == digest, (out, err))
    return raw


def directory_preference(f):
    name = "directory-first"
    row = f.record(name)
    row["archiveURL"] = f"https://{RAW}/outside-release-policy"
    source = f.tmp / name
    files, _ = package_files(name)
    for path, _, contents in files:
        write(source / path, contents)
    location = f.cache.parent / row["directory"]
    location.parent.mkdir(exist_ok=True)
    location.symlink_to(source, target_is_directory=True)
    write(f.cache, f.body(row), 0o600)
    install = ("package", "install", name, "--registry", "main", GRANT)
    f.expect([], *install, code=1)
    location.unlink()
    shutil.copytree(source, location)
    write(f.cache, f.body(row, row), 0o600)
    f.expect([], *install, code=1)
    write(f.cache, f.body(row), 0o600)
    f.expect([], *install)
    entry = json.loads(f.lockfile.read_bytes())["packages"][name]
    equal(entry["source"], {"kind": "Registry", "reference": str(location)}, "present directory wins")



def releases(f):
    wire, tree = archive(f)
    row = f.record(wire=wire)
    write(f.cache, f.body(row), 0o600)
    saved = f.stable()
    install = ("package", "install", "demo", "--registry", "main")
    f.expect([], *install, code=1)
    equal(f.stable(), saved, "offline release refusal")
    hostile = {**row, "archiveURL": row["archiveURL"].replace(SITE, f"{SITE}:443")}
    write(f.cache, f.body(hostile), 0o600)
    f.expect([], *install, GRANT, code=1)
    write(f.cache, f.body(row), 0o600)
    for refused in (f"https://{RAW}/unexpected", f"https://{ASSETS}:444/asset", f"https://{ASSETS}/asset#fragment"):
        f.responses[SITE, RELEASE_PATH] = reply(302, headers=[("Location", refused)])
        f.expect([(SITE, RELEASE_PATH)], *install, GRANT, code=1)
    asset = "/arbitrary?ticket=transient"
    f.responses[SITE, RELEASE_PATH] = reply(302, headers=[("Location", f"https://{ASSETS}{asset}")])
    hops = [(SITE, RELEASE_PATH), (ASSETS, asset)]
    f.responses[ASSETS, asset] = reply(307, headers=[("Location", f"https://{ASSETS}/second-hop")])
    f.expect(hops, *install, GRANT, code=1)
    other_wire, _ = archive(f, name="other")
    foreign_dependency, _ = archive(f, dependencies=({"packageId": "outside", "registry": "second"},))
    f.responses[ASSETS, asset] = reply(200, headers=[("Content-Length", str(5 * 1024**3 + 1))], unframed=True)
    f.expect(hops, *install, GRANT, code=1)
    equal(f.stable(), saved, "oversized declared archive left store untouched")
    for offered, diagnosis in ((b"not a ZIP", "invalid package archive"),
                               (other_wire, "registry archive manifest mismatch"),
                               (foreign_dependency, "dependency is outside the registry grant")):
        changed = {**row, "archiveSHA256": hashlib.sha256(offered).hexdigest()}
        write(f.cache, f.body(changed), 0o600)
        f.responses[ASSETS, asset] = reply(200, offered)
        _, err = f.expect(hops, *install, GRANT, code=1)
        require(diagnosis in err, err)
        equal(f.stable(), saved, "bad archive left store untouched")
    write(f.cache, f.body(row), 0o600)
    f.responses[ASSETS, asset] = reply(200, wire, chunked=True)
    displaced = f.cache.with_suffix(".displaced")
    f.expect(hops, *install, GRANT, code=1, fault="replace", race_from=f.cache, race_to=displaced)
    displaced.rename(f.cache)
    equal(f.stable(), saved, "stale release offer left store untouched")
    f.expect(hops, *install, GRANT, code=1, fault="precommit")
    equal(f.stable(), saved, "cancelled release refusal")
    f.responses[SITE, RELEASE_PATH] = reply(302, headers=[("Location", f"https://{ASSETS}:443{asset}")])
    f.explicit_asset_port = True
    f.expect(hops, *install, GRANT)
    f.explicit_asset_port = False
    f.responses[SITE, RELEASE_PATH] = reply(302, headers=[("Location", f"https://{ASSETS}{asset}")])
    entry = json.loads(f.lockfile.read_bytes())["packages"]["demo"]
    equal(entry["source"], {"kind": "Registry", "reference": row["archiveURL"],
                            "archiveDigestAlgorithm": "sha256", "archiveDigest": "sha256:" + hashlib.sha256(wire).hexdigest()},
          "archive pin")
    equal((entry["registry"], entry["integrity"]["digest"]), ("main", tree), "independent tree pin")
    require(f.db.is_file() and (f.store / "demo/workflow.json").is_file()
            and (f.store / ".pkg-admissions/demo.json").is_file(), "release store effects")
    f.expect([], "package", "list", production=True)
    filtered = ("--registry", "main", "--tag", "selected")
    out, _ = f.expect([], "package", "list", *filtered, production=True)
    require("no packages found" in out, out)
    f.responses[RAW, RAW_PATH] = reply(200, f.body({**row, "tags": ["selected"]}))
    out, _ = f.expect([(RAW, RAW_PATH)], "package", "list", *filtered, "--refresh", GRANT)
    require("demo" in out, out)
    out, _ = f.expect([(RAW, RAW_PATH)], "workflow", "package", "status", "demo", *filtered, "--refresh", GRANT)
    require("demo" in out, out)
    lock = f.lockfile.read_bytes()
    f.cache.unlink()
    shutil.rmtree(f.store / "demo")
    f.expect([], "workflow", "package", "ci", "demo", code=1)
    f.expect(hops, "workflow", "package", "ci", "demo", GRANT)
    equal(f.lockfile.read_bytes(), lock, "replay pins")
    malformed = json.loads(lock)
    malformed["packages"]["demo"]["source"]["archiveDigestAlgorithm"] = 42
    write(f.lockfile, compact(malformed))
    bad_lock = f.stable()
    f.expect([], "package", "ci", "demo", GRANT, code=1)
    equal(f.stable(), bad_lock, "malformed archive pin refused before IO")
    malformed = json.loads(lock)
    malformed["packages"]["demo"]["integrity"]["digest"] = "sha256:" + "0" * 64
    write(f.lockfile, compact(malformed))
    bad_lock = f.stable()
    f.expect(hops, "package", "ci", "demo", GRANT, code=1)
    equal(f.stable(), bad_lock, "remote replay refused wrong tree pin")
    write(f.lockfile, lock)
    wire2 = alternate_wire(f, wire, tree)
    write(f.cache, f.body(f.record(wire=wire2)), 0o600)
    f.responses[ASSETS, asset] = reply(200, wire2)
    saved = f.stable()
    _, err = f.expect(hops, "package", "install", "demo", "--locked", GRANT, code=1)
    require("archive digest mismatch" in err, err)
    equal(f.stable(), saved, "changed encoding refused without writes")
    f.responses[ASSETS, asset] = reply(200, wire)
    f.expect(hops, "package", "install", "demo", "--locked", GRANT)
    equal(f.lockfile.read_bytes(), lock, "locked install ignores index")
    newer, new_tree = archive(f, version="2.0.0")
    next_offer = f.record(version="2.0.0", wire=newer)
    next_path = next_offer["archiveURL"].removeprefix(f"https://{SITE}")
    f.responses[SITE, next_path] = reply(200, newer)
    write(f.cache, f.body(next_offer), 0o600)
    f.expect([(SITE, next_path)], "package", "update", "demo", "--dry-run", GRANT)
    equal(f.lockfile.read_bytes(), lock, "dry-run keeps pins")
    f.expect([(SITE, next_path)], "package", "update", "demo", GRANT)
    entry = json.loads(f.lockfile.read_bytes())["packages"]["demo"]
    equal((entry["version"], entry["integrity"]["digest"]), ("2.0.0", new_tree), "updated tree pin")


def raw_pin(f):
    wire, tree = archive(f)
    wire2 = alternate_wire(f, wire, tree)
    row = f.record(wire=wire)
    f.cache.parent.mkdir(parents=True, mode=0o700)
    write(f.cache, f.body(row), 0o600)
    f.responses[SITE, RELEASE_PATH] = reply(200, wire)
    f.expect([(SITE, RELEASE_PATH)], "package", "install", "demo", "--registry", "main", GRANT)
    saved = f.stable()
    f.responses[SITE, RELEASE_PATH] = reply(200, wire2)
    f.expect([(SITE, RELEASE_PATH)], "package", "ci", "demo", GRANT, code=1)
    equal(f.stable(), saved, "raw archive pin enforced")


def main():
    driver, noko, work = (Path(arg).resolve() for arg in sys.argv[1:4])
    witness = sys.argv[4] if len(sys.argv) > 4 else ""
    witnesses = {"grant": omitted_grant, "stale_index": stale_index, "raw_pin": raw_pin}
    with ExitStack() as stack:
        f = Fixture(work, driver, noko, stack)
        if witness:
            witnesses[witness](f)
        else:
            package_reads(f)
            # Both suites have a check.py.
            path = Path(__file__).resolve().parents[1] / "node_catalog" / "check.py"
            spec = importlib.util.spec_from_file_location("node_checks", path)
            nodes = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(nodes)
            nodes.registry_refresh(f, RAW, RAW_PATH, GRANT, reply)
            directory_preference(f)
            releases(f)
    print("registry query and release fixtures passed")


if __name__ == "__main__":
    main()
