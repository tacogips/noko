"""Drive the built noko binaries against private synthetic plugins.

Usage: check.py SCRATCH SIGNER NOKO... . Every file lives below SCRATCH and the
only network peer is a catalog server owned by this process on 127.0.0.1.
"""
import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import threading

REGISTRY = "local-fixture"
SCRIPT = '#!/bin/sh\nprintf "%s|" "$@"\npwd -P\n'


class Catalog(http.server.ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.objects = {}
        self.requests = []

    def url(self, name):
        return f"http://127.0.0.1:{self.server_address[1]}/{name}"


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        self.server.requests.append(self.path)
        body = self.server.objects.get(self.path.lstrip("/"))
        self.send_response(200 if body is not None else 404)
        body = body or b""
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def log_message(self, *args):
        pass


def sha(data):
    return hashlib.sha256(data).hexdigest()


def manifest(plugin, command, extra=""):
    return (f'id = "{plugin}"\nname = "Fixture"\nversion = "1.0.0"\n'
            f'[[commands]]\nname = "{command}"\nexecutable = "run.sh"\n{extra}')


def private_write(path, text, mode=0o600):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(mode)


class World:
    def __init__(self, scratch, binary, catalog, signer):
        self.root = Path(tempfile.mkdtemp(prefix="world.", dir=scratch)).resolve()
        self.binary, self.catalog, self.signer = binary, catalog, signer
        for name in ("home", "work", "xdg"):
            (self.root / name).mkdir(mode=0o700)
        self.home, self.work, self.xdg = (self.root / n for n in ("home", "work", "xdg"))
        self.env = {"HOME": str(self.home), "XDG_CONFIG_HOME": str(self.xdg),
                    "PATH": "/usr/bin:/bin", "TMPDIR": os.environ["TMPDIR"]}

    def run(self, *args, code=0, text=None, cwd=None, data=""):
        done = subprocess.run([self.binary, *args], cwd=cwd or self.work, env=self.env,
                              input=data, capture_output=True, text=True, timeout=120)
        output = done.stdout + done.stderr
        if done.returncode != code or (text is not None and text not in output):
            raise SystemExit(f"{args}: expected {code} {text!r}, got {done.returncode}\n{output}")
        return done.stdout

    def source(self, directory, plugin, command, extra="", script=SCRIPT):
        base = self.root / directory
        private_write(base / "noko-plugin.toml", manifest(plugin, command, extra))
        private_write(base / "run.sh", script, 0o700)
        return base

    def public_key(self):
        return subprocess.run([self.signer], input=b"", capture_output=True, check=True,
                              timeout=60).stdout.split()[0].decode()

    def config(self, body="", catalog=False, base=None):
        if catalog:
            body += (f'[plugin.catalog]\nurl = "{self.catalog.url("index.json")}"\n'
                     f'registry_id = "{REGISTRY}"\nkeys = ["ed25519:{self.public_key()}"]\n')
        private_write((base or self.xdg) / "noko" / "config.toml", body)

    def publish(self, plugin, command, serial, extra=""):
        text = manifest(plugin, command, extra)
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for name, data, mode in (("noko-plugin.toml", text, 0o600), ("run.sh", SCRIPT, 0o700)):
                info = tarfile.TarInfo(name)
                info.size, info.mode = len(data.encode()), mode
                tar.addfile(info, io.BytesIO(data.encode()))
        archive = archive.getvalue()
        manifest_pin, archive_pin = "sha256:" + sha(text.encode()), "sha256:" + sha(archive)
        message = "\n".join(["noko-plugin-release-v1", REGISTRY, plugin, "1.0.0", "any",
                             manifest_pin, archive_pin, str(serial)]) + "\n"
        key, signature = subprocess.run([self.signer], input=message.encode(), capture_output=True,
                                        check=True, timeout=60).stdout.decode().split()
        name = f"{plugin}.tar"
        self.catalog.objects[name] = archive
        self.catalog.objects["index.json"] = json.dumps({
            "registry": {"id": REGISTRY},
            "packages": [{
                "name": plugin, "directory": plugin, "archiveURL": self.catalog.url(name),
                "archiveSHA256": archive_pin,
                "pluginRelease": {
                    "registryId": REGISTRY, "pluginId": plugin, "version": "1.0.0", "target": "any",
                    "manifestSHA256": manifest_pin, "archiveSHA256": archive_pin,
                    "catalogSerial": serial, "manifest": text,
                    "signatures": [{"keyId": sha(bytes.fromhex(key)), "algorithm": "ed25519",
                                    "signature": signature}],
                },
            }],
        }).encode()

    def store(self):
        return self.home / ".noko" / "plugins"


def local_install(world):
    source = world.source("source", "demo", "hello")
    package = world.source("package", "demo", "hello")
    private_write(package / "noko-package.json", "{}")
    world.run("node", "install", str(package), code=2, text="noko package install")
    world.run("node", "install", "other", "--source", str(source), code=1,
              text="does not match requested identifier")
    assert not (world.store() / "installed" / "demo").exists()
    world.run("node", "install", "demo", "--source", str(source))
    world.run("node", "install", "demo", "--source", str(source), code=1, text="already installed")
    assert world.run("plugin", "exec", "--list") == "hello\n"
    out = world.run("plugin", "exec", "--sandbox", "auto", "hello", "--", "--scope", "project",
                    "--working-dir", "/nowhere")
    assert out.startswith("--scope|project|--working-dir|/nowhere|"), out
    listed = world.run("plugin", "list")
    assert "demo" in listed, listed

    world.run("plugin", "exec", "--grant-cwd", "read", "hello", cwd=world.home, code=1,
              text="protected cwd")
    out = world.run("plugin", "exec", "--grant-cwd", "read", "hello")
    assert out.endswith(f"{world.work}\n"), out
    world.run("plugin", "exec", "--grant-cwd", "write", "hello", code=1,
              text="does not declare write access")

    installed = world.store() / "installed" / "demo" / "run.sh"
    installed.write_text("#!/bin/sh\necho tampered\n")
    world.run("plugin", "exec", "hello", code=1, text="executable changed")
    installed.write_text(SCRIPT)
    world.run("plugin", "exec", "hello")
    record = world.store() / "installed" / "demo" / "noko-plugin.toml"
    original = record.read_text()
    record.write_text(original + "# drift\n")
    world.run("plugin", "exec", "hello", code=1, text="manifest changed")
    record.write_text(original)

    world.config('[plugin.exec]\ndenied_commands = ["hello"]\n')
    world.run("plugin", "exec", "hello", code=1, text="denied by policy")
    world.env["XDG_CONFIG_HOME"] = "relative"
    world.run("plugin", "exec", "hello")
    world.config('[plugin.exec]\ndenied_commands = ["hello"]\n', base=world.home / ".config")
    world.run("plugin", "exec", "hello", code=1, text="denied by policy")


def actions(world):
    source = world.source(
        "source", "acting", "acting",
        '[[actions]]\nname = "report"\nexecutable = "run.sh"\nworkflow_ids = ["acting/report"]\n'
        'args = ["fixed"]\n')
    world.run("node", "install", "acting", "--source", str(source), "--scope", "project")
    out = world.run("plugin", "action", "acting", "report", "--offline", "--", "tail")
    assert out.startswith("fixed|tail|"), out
    world.run("plugin", "action", "acting", "missing", code=2, text="plugin action not found")
    world.run("plugin", "action", "absent", "report", "--offline", code=2,
              text="plugin action not found")


def acquisition(world):
    world.publish("remote", "greet", 5)
    world.run("plugin", "download", "remote", code=1, text="endpoint is not configured")
    world.config(catalog=True)
    out = world.run("plugin", "download", "remote", "--dry-run")
    assert out.startswith("remote\t1.0.0\tsha256:"), out
    assert not world.store().exists()

    world.publish("hooked", "hook", 5, '[[build]]\ncommand = "run.sh"\n')
    world.run("plugin", "download", "hooked", code=1, text="declares build hooks")
    assert not world.store().exists()

    world.publish("remote", "greet", 5)
    world.run("plugin", "download", "remote")
    assert (world.store() / "verified-releases" / "remote.json").is_file()
    assert json.loads((world.store() / "catalog-serials.json").read_text()) == {REGISTRY: 5}
    world.run("plugin", "download", "remote", code=1, text="already installed")
    world.run("plugin", "exec", "greet")

    world.publish("older", "old", 4)
    world.run("plugin", "download", "older", code=1, text="older than the last accepted serial")
    assert not (world.store() / "installed" / "older").exists()
    world.publish("older", "old", 6)
    world.run("plugin", "download", "older")

    world.publish("lazy", "wake", 7)
    world.config("[plugin.exec]\nauto_install = false\n", catalog=True)
    world.run("plugin", "exec", "wake", code=2, text="plugin command not found")
    world.config(catalog=True)
    world.run("plugin", "exec", "--offline", "wake", code=2, text="plugin command not found")
    world.run("plugin", "exec", "wake", "--", "up")

    world.publish("viaregistry", "via", 8)
    world.run("node", "install", "viaregistry", "--registry", "other-registry", code=1,
              text="not the configured plugin catalog")
    world.run("node", "install", "viaregistry", "--registry", REGISTRY)
    world.run("plugin", "exec", "via")

    private_write(world.work / ".noko" / "config.toml", "[plugin.catalog]\n")
    world.run("plugin", "download", "another", code=1, text="user-only")


def installed(world, plugin, command, extra="", script=SCRIPT, scope="user"):
    source = world.source(f"source-{plugin}-{scope}", plugin, command, extra, script)
    world.run("node", "install", plugin, "--source", str(source), "--scope", scope)


def stored_records(world):
    # An interrupted install leaves a tree without a record. The next one removes it.
    installed(world, "first", "first")
    debris = world.store() / "installed" / "demo" / "debris"
    private_write(debris, "left behind")
    installed(world, "demo", "hello")
    assert not debris.exists()
    index = (world.store() / "registry.json").read_text()
    assert index.endswith("\n") and not index.endswith("\n\n"), index
    records = {record["id"]: record for record in json.loads(index)["records"]}
    assert list(records) == ["demo", "first"], index
    assert records["demo"]["trust_tier"] == "Read", index
    assert records["demo"]["binary_digests"] == {"run.sh": sha(SCRIPT.encode())}, index
    # HOME as the working directory names one store, not two.
    world.run("plugin", "exec", "hello", cwd=world.home)
    package = world.source("riela", "other", "other")
    private_write(package / "riela-package.json", "{}")
    world.run("node", "install", "other", "--source", str(package), code=2,
              text="noko package install")


def launch_refusals(world):
    installed(world, "speaker", "say",
              'args = ["greet"]\nflags = [{ name = "color", takes_value = true }]\n')
    installed(world, "scoped", "send", 'host_scopes = ["mail:write"]\n')
    installed(world, "writer", "save", 'cwd_access = "write"\n')
    installed(world, "console", "prompt", 'stdin = "tty"\n')
    installed(world, "buffered", "slurp", script="#!/bin/sh\ncat\n")
    installed(world, "streamed", "pipe", 'stdin = "stream"\n', script="#!/bin/sh\ncat\n")
    installed(world, "killed", "die", script="#!/bin/sh\nkill -TERM $$\n")

    world.run("plugin", "exec", "send", code=1, text="below the required tier")
    world.run("plugin", "exec", "save", code=1, text="below the required tier")
    world.run("plugin", "exec", "--grant-cwd", "write", "save", code=1,
              text="below the required tier")
    world.run("plugin", "exec", "prompt", code=1, text="tty mode is not supported")
    assert world.run("plugin", "exec", "slurp", data="from-caller") == "from-caller"
    assert world.run("plugin", "exec", "pipe", data="from-caller") == "from-caller"
    world.run("plugin", "exec", "die", code=1, text="terminated by signal")

    # Denials apply to the fixed prefix joined with the trailing arguments.
    world.config('[plugin.exec]\ndenied_commands = ["say greet loud"]\n')
    world.run("plugin", "exec", "say", "--", "loud", code=1, text="denied by policy")
    assert world.run("plugin", "exec", "say", "--", "soft").startswith("greet|soft|")
    # A project layer adds denials and cannot remove the user's.
    project = world.work / ".noko" / "config.toml"
    private_write(project, "[plugin.exec]\ndenied_commands = []\n")
    world.run("plugin", "exec", "say", "--", "loud", code=1, text="denied by policy")
    private_write(project, '[plugin.exec]\ndenied_commands = ["say"]\n')
    world.run("plugin", "exec", "say", "--", "soft", code=1, text="denied by policy")
    project.unlink()

    drifted = world.store() / "installed" / "speaker" / "noko-plugin.toml"
    drifted.write_text(drifted.read_text() + "# drift\n")
    out = world.run("plugin", "exec", "--list", text="skipping plugin speaker")
    assert "say\n" not in out and "slurp\n" in out, out


def scopes(world):
    action = ('[[actions]]\nname = "report"\nexecutable = "run.sh"\n'
              'workflow_ids = ["twin/report"]\n')
    installed(world, "twin", "both", action, scope="project")
    # --working-dir selects the project store from any current directory.
    world.run("plugin", "exec", "both", "--working-dir", str(world.work), cwd=world.home)
    world.run("plugin", "exec", "both", "--scope", "project")
    world.run("plugin", "exec", "--grant-cwd", "read", "both", code=1, text="protected cwd")
    installed(world, "twin", "both", action)
    world.run("plugin", "exec", "both", code=1, text="ambiguous")
    world.run("plugin", "action", "twin", "report", "--offline", code=1, text="ambiguous")


def refused_releases(world):
    world.config(catalog=True)
    serials = world.store() / "catalog-serials.json"

    world.publish("remote", "greet", 5)
    index = json.loads(world.catalog.objects["index.json"])
    signature = index["packages"][0]["pluginRelease"]["signatures"][0]
    first = "0" if signature["signature"][0] != "0" else "1"
    signature["signature"] = first + signature["signature"][1:]
    world.catalog.objects["index.json"] = json.dumps(index).encode()
    world.run("plugin", "download", "remote", "--dry-run", code=1, text="no trusted signature")
    world.run("plugin", "download", "remote", code=1, text="no trusted signature")
    assert not world.store().exists()

    world.publish("remote", "greet", 5)
    archive = world.catalog.objects["remote.tar"]
    world.catalog.objects["remote.tar"] = archive + bytes(512)
    world.run("plugin", "download", "remote", code=1, text="archive digest mismatch")
    assert not world.store().exists() and not serials.exists()
    world.catalog.objects["remote.tar"] = archive
    world.run("plugin", "download", "remote")
    assert json.loads(serials.read_text()) == {REGISTRY: 5}

    # Auto-install never brings in host scopes or hooks.
    world.publish("scoped", "send", 6, 'host_scopes = ["mail:write"]\n')
    world.run("plugin", "exec", "send", code=1, text="requires host scopes")
    world.publish("eventful", "watch", 6, '[[events]]\nkind = "fixture"\n')
    world.run("plugin", "exec", "watch", code=1, text="noko plugin download eventful")
    for plugin in ("scoped", "eventful"):
        assert not (world.store() / "installed" / plugin).exists()

    # Denial, offline mode, usage errors and a user opt-out reach no network.
    world.publish("lazy", "wake", 6)
    before = len(world.catalog.requests)
    world.run("plugin", "exec", "--offline", "wake", code=2, text="plugin command not found")
    world.run("plugin", "exec", "--sandbox", "off", "wake", code=2, text="usage:")
    world.config('[plugin.exec]\ndenied_commands = ["wake"]\n', catalog=True)
    world.run("plugin", "exec", "wake", code=1, text="denied by policy")
    world.config("[plugin.exec]\nauto_install = false\n", catalog=True)
    private_write(world.work / ".noko" / "config.toml", "[plugin.exec]\nauto_install = true\n")
    world.run("plugin", "exec", "wake", code=2, text="plugin command not found")
    assert len(world.catalog.requests) == before, world.catalog.requests[before:]
    assert not (world.store() / "installed" / "lazy").exists()


def main():
    os.umask(0o077)
    scratch, signer = Path(sys.argv[1]).resolve(), str(Path(sys.argv[2]).resolve())
    binaries = [str(Path(p).resolve()) for p in sys.argv[3:]]
    if not binaries:
        raise SystemExit("usage: check.py SCRATCH SIGNER NOKO...")
    server = Catalog()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        for binary in binaries:
            for case in (local_install, actions, acquisition, stored_records, launch_refusals,
                         scopes, refused_releases):
                server.objects.clear()
                case(World(scratch, binary, server, signer))
                print(f"passed {case.__name__} with {Path(binary).name}", flush=True)
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
