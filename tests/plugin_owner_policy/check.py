"""Gate for the owner plugin policy (verify:plugin-owner-policy).

Package boundaries, source rules, the Lean contract, native tests with fatal bad
memory in debug and -o:speed, an independent consumer and private-access probe,
Quint witnesses and seeded runs replayed through production with targeted
mutants, and the linked `noko` CLI in both modes over synthetic private roots.
Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch.
Complete logs stay under .raven. Nothing is removed here.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
# The focused check loads this module by path, so its own directory is not on the path.
sys.path.append(str(Path(__file__).resolve().parent))
from dispatch import dispatch_fault  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PURE = ROOT / "odin/pluginpolicy"
STORE = PURE / "local"
CLI = ROOT / "odin/plugincli"
TESTS = ROOT / "tests/plugin_owner_policy"
MODEL = PURE / "model.qnt"
SEEDS = 20
STEPS = 14
WITNESSES = ["deny_run", "owner_allow_run", "project_relax_run", "auto_run", "bad_input_run", "sandbox_run",
             "egress_run", "stale_run", "held_commit_run"]
CONSENT_MODEL = PURE / "consent.qnt"
CONSENT_WITNESSES = ["grant_run", "refusal_run", "drift_run", "shadow_run", "conflict_run"]
CONSENT_MUTANTS = {
    "stale_tree": ("drift_run", "st.result"),
    "open_hosts": ("refusal_run", "st.a"),
}
# mutant: (witness that must fail, compared field that must differ)
MUTANTS = {
    "drop_project_rules": ("deny_run", "st.merged"),
    "project_on": ("project_relax_run", "st.project"),
    "accept_stale": ("stale_run", "st.user"),
    # This world has no installation, so an empty host set cannot write here.
    # The consent replay below checks the write it would make with evidence.
    "open_hosts": ("egress_run", "st.refusal"),
}
DIGEST = "0123456789abcdef" * 4
PROJECT_REFUSAL = "project configuration cannot relax execution policy"
SANDBOX_REFUSAL = "sandbox opt-out requires an approved immutable release"
EGRESS_REFUSAL = "egress approval requires an approved immutable release"
SANDBOX_MISSING = "no matching sandbox approval to revoke"
EGRESS_MISSING = "no matching egress approval to revoke"
STAMP = "2025-01-02T03:04:05Z"


def require(ok, detail):
    if not ok:
        raise RuntimeError(detail)


def snapshot(root):
    """Every path below root with its mode, identity and bytes."""
    seen = {}
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        data = path.read_bytes() if path.is_file() and not path.is_symlink() else None
        seen[str(path.relative_to(root))] = (info.st_mode, info.st_ino, data)
    return seen


def private_dir(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def private_file(path, text):
    path.write_text(text)
    os.chmod(path, 0o600)


class World:
    """One synthetic home and project. No ambient variable is inherited."""

    def __init__(self, work, binary, label, xdg=True):
        self.binary = binary
        self.base = private_dir(work / label)
        self.home = private_dir(self.base / "home dir")
        self.project = private_dir(self.base / "work dir")
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home)}
        if xdg:
            self.env["XDG_CONFIG_HOME"] = str(self.base / "xdg")
        config = self.base / "xdg" if xdg else self.home / ".config"
        self.user_file = config / "noko/config.toml"
        self.project_file = self.project / ".noko/config.toml"

    def run(self, *args, cwd=None):
        return subprocess.run([str(self.binary), "plugin", *args], capture_output=True, text=True,
                              timeout=60, env=self.env, cwd=cwd or self.project)

    def expect(self, args, code=0, out="", err=""):
        result = self.run(*args)
        got = (result.returncode, result.stdout, result.stderr)
        want = (code, out, err + "\n" if err else "")
        require(got == want, f"{args}: got {got!r} want {want!r}")

    def refuse(self, args, message, code=1):
        before = snapshot(self.base)
        self.expect(args, code=code, err=message)
        require(snapshot(self.base) == before, f"{args}: a refusal changed the fixture")

    def usage(self, args):
        before = snapshot(self.base)
        result = self.run(*args)
        require(result.returncode == 2 and result.stdout == ""
                and result.stderr.startswith("usage: noko plugin config-dir ID"), f"{args}: {result!r}")
        require(snapshot(self.base) == before, f"{args}: usage changed the fixture")

    def show(self, body, *extra):
        self.expect(["config", "show", *extra], out=body + "\n")


LIFECYCLE_USAGE = (
    "noko plugin: error: usage: noko plugin {list [--output text|json]|enable <id>|disable <id>|log <id>|install <dir>"
    "|link <dir>|unlink <id>|uninstall <id>|update <id> <dir>|trust <id> --tier read|write|emit|search [query]}"
    " [--trust write|emit] [--yes] [--scope user|project] [--working-dir DIR]"
)


def family_suite(work, binary, label):
    """The lifecycle words keep their own owner beside the policy words."""
    family = World(work, binary, label + "-family")
    family.expect(["config", "deny", "writer"])
    family.show('[plugin.exec]\ndenied_commands = ["writer"]\n')
    # The registry words run while the store is absent.
    family.expect(["list"])
    family.expect(["list", "--output", "json"], out="[]\n")
    for word in ("enable", "disable", "log"):
        family.refuse([word, "fixture"], "noko plugin: error: plugin is not registered")
        family.refuse([word], LIFECYCLE_USAGE, code=2)
    # Discovery last: it creates the store.
    wanted = f"{store_of(family.home)}/config/fixture\n"
    family.expect(["config-dir", "fixture"], out=wanted)
    before = snapshot(family.base)
    family.expect(["config-dir", "fixture"], out=wanted)
    require(snapshot(family.base) == before, "repeat discovery changed the store")
    family.expect(["list"])


def cli_suite(work, binary, label):
    w = World(work, binary, label)
    project = ["--scope", "project"]

    # Missing files are empty and show creates nothing.
    before = snapshot(w.base)
    w.show("[plugin.exec]\n")
    w.show("[plugin.exec]\n", *project)
    require(snapshot(w.base) == before, "show created state")

    # config-dir discovery runs in its own world, see config_dir_suite.
    for identifier in ("INVALID!", "a" * 64, "a" * 65, "ab-", "a.b", "a_b", "a/b", "a b", "é", "",
                       "apple", "apple-x", "kaiba", "monja-1", "noko", "all", "local"):
        w.refuse(["config-dir", identifier], "invalid plugin ID")
    for args in (["config-dir"], ["config-dir", "a", "b"], ["config-dir", "-a"], ["config-dir", "a", "--ensure"],
                 ["config-dir", "a", "--output", "json"], ["config"], ["config", "wipe"],
                 ["config", "show", "--output", "json"], ["config", "show", "--scope=user"],
                 ["config", "show", "--scope", "shared"], ["config", "show", "--working-dir"],
                 ["config", "show", "--scope", "user", "--scope", "project"], ["config", "show", "--"],
                 ["config", "deny", "--all"], ["config", "set-auto-install", "true"],
                 ["config", "set-sandbox", "true"], ["config", "set-sandbox", "fixture", "off"],
                 ["config", "set-egress", "--release", "r"],
                 ["config", "set-egress", "--release", "r", "--clear", "--allow-host", "example.test"],
                 ["config", "set-egress", "--release", "r", "--allow-host", ""]):
        w.usage(args)

    # Project restrictions are refused before any file exists.
    release = f"fixture@1.0.0+sha256:{DIGEST}"
    for args in (["config", "allow", "writer"], ["config", "set-auto-install", "on"],
                 ["config", "set-sandbox", "false"], ["config", "set-sandbox", "true", "--release", release],
                 ["config", "set-egress", "--release", release, "--clear"]):
        w.refuse([*args, *project], PROJECT_REFUSAL)

    # Release transitions refuse for owner scope too.
    w.refuse(["config", "set-sandbox", "false"], SANDBOX_REFUSAL)
    w.refuse(["config", "set-sandbox", "false", "--release", release], SANDBOX_REFUSAL)
    w.refuse(["config", "set-sandbox", "true", "--release", release], SANDBOX_MISSING)
    w.refuse(["config", "set-egress", "--release", release, "--clear"], EGRESS_MISSING)
    for hosts in (["example.test"], ["example.test", "example.test"], ["b.example.test", "a.example.test"]):
        pairs = [item for host in hosts for item in ("--allow-host", host)]
        w.refuse(["config", "set-egress", "--release", release, *pairs], EGRESS_REFUSAL)
    for bad in (f"fixture@1.0+sha256:{DIGEST}", f"fixture@01.0.0+sha256:{DIGEST}", "fixture@1.0.0+sha256:abc",
                f"fixture@1.0.0+sha256:{DIGEST[:-1]}g", f"INVALID!@1.0.0+sha256:{DIGEST}", ""):
        w.refuse(["config", "set-sandbox", "false", "--release", bad], "invalid release ID")
    for rule in ("a  b", "A", "a;b", " a", ""):
        w.refuse(["config", "deny", rule], "invalid denied command rule")

    # Planted record and receipt files beside the configuration confer nothing.
    # Proof comparisons are exercised by consent_suite.
    forged = World(work, binary, label + "-forged")
    private_dir(forged.user_file.parent.parent)
    private_dir(forged.user_file.parent)
    for name in ("registry.json", "approval.json"):
        private_file(forged.user_file.parent / name, f'{{"release": "{release}", "approved": true}}\n')
    forged.refuse(["config", "set-sandbox", "false", "--release", release], SANDBOX_REFUSAL)
    forged.refuse(["config", "set-sandbox", "true", "--release", release], SANDBOX_MISSING)
    forged.refuse(["config", "set-egress", "--release", release, "--allow-host", "example.test"], EGRESS_REFUSAL)
    forged.refuse(["config", "set-egress", "--release", release, "--clear"], EGRESS_MISSING)

    # Both layers, order, repeated deny, owner allow and fresh processes.
    w.expect(["config", "deny", "delete"])
    w.expect(["config", "deny", "reader digest"])
    w.expect(["config", "deny", "reader digest"])
    w.expect(["config", "deny", "delete", *project])
    w.expect(["config", "deny", "remove all", *project])
    require(w.user_file.read_text() == '[plugin.exec]\ndenied_commands = ["delete", "reader digest"]\n', "user bytes")
    require(w.project_file.read_text() == '[plugin.exec]\ndenied_commands = ["delete", "remove all"]\n', "project bytes")
    for path in (w.user_file, w.project_file):
        require(path.stat().st_mode & 0o777 == 0o600 and path.parent.stat().st_mode & 0o777 == 0o700, "modes")
    merged = '[plugin.exec]\ndenied_commands = ["delete", "reader digest", "remove all"]\n'
    w.show(merged)
    w.show(merged, *project)
    w.refuse(["config", "allow", "delete", *project], PROJECT_REFUSAL)
    w.expect(["config", "allow", "delete"])
    w.show('[plugin.exec]\ndenied_commands = ["reader digest", "delete", "remove all"]\n')

    # auto_install: project false wins, project true or absence keeps intent.
    rules = 'denied_commands = ["reader digest", "delete", "remove all"]\n'
    w.expect(["config", "set-auto-install", "on"])
    w.show("[plugin.exec]\nauto_install = true\n" + rules)
    w.expect(["config", "set-auto-install", "off", *project])
    w.show("[plugin.exec]\nauto_install = false\n" + rules)
    w.expect(["config", "set-auto-install", "off"])
    private_file(w.project_file, "[plugin.exec]\nauto_install = true\n")
    w.show('[plugin.exec]\nauto_install = false\ndenied_commands = ["reader digest"]\n')
    w.expect(["config", "set-auto-install", "on"])
    w.show('[plugin.exec]\nauto_install = true\ndenied_commands = ["reader digest"]\n')

    # Working directory selection and relative resolution.
    other = private_dir(w.base / "other")
    w.expect(["config", "deny", "writer", *project, "--working-dir", str(other)])
    require((other / ".noko/config.toml").exists(), "working-dir was ignored")
    nested = private_dir(w.project / "nested")
    w.expect(["config", "deny", "writer", *project, "--working-dir", "nested"])
    require((nested / ".noko/config.toml").exists(), "relative working-dir was ignored")
    w.refuse(["config", "show", "--working-dir", "../other"], "invalid working directory")
    w.refuse(["config", "show", "--working-dir", str(w.base / "missing")], "invalid working directory")

    # Unrelated user data survives. Unrelated project data is never imported.
    private_file(w.user_file, '# note\ntheme = "dark"\n[plugin.catalog]\nregistry_id = "custom"\n'
                              'keys = [\n  "k",\n]\n[plugin.exec]\ndenied_commands = []\n')
    private_file(w.project_file, 'imported = 1\n[plugin.catalog]\nregistry_id = "foreign"\n')
    kept = 'theme = "dark"\n\n[plugin.catalog]\nkeys = ["k"]\nregistry_id = "custom"\n\n[plugin.exec]\n'
    w.show(kept + "denied_commands = []\n")
    w.expect(["config", "deny", "writer"])
    require(w.user_file.read_text() == kept + 'denied_commands = ["writer"]\n', "unrelated data was lost")

    # Malformed, unsupported and unsafe documents refuse and stay as they are.
    private_file(w.project_file, "")
    cases = {
        "[plugin.exec]\ndenied_commands = 'delete'\n": "invalid denied_commands",
        "[plugin.exec]\ndenied_commands = ['bad;rule']\n": "invalid denied_commands",
        "[plugin.exec]\nauto_install = 'yes'\n": "invalid auto_install",
        "[plugin.exec]\nunsandboxed = []\n": "unsupported plugin policy record",
        "[plugin.exec.approvals]\nid = 'x'\n": "unsupported plugin policy record",
        "plugin = 1\n": "invalid plugin configuration",
        "[plugin]\nexec = 1\n": "invalid exec configuration",
        "[[plugin]]\n": "invalid or unsupported configuration",
        "a = 1.5\n": "invalid or unsupported configuration",
        "garbage\n": "invalid or unsupported configuration",
    }
    good = w.user_file.read_text()
    for text, message in cases.items():
        private_file(w.user_file, text)
        w.refuse(["config", "deny", "writer"], message)
        w.refuse(["config", "show"], message)
    private_file(w.user_file, "#" * (1024 * 1024 + 1))
    w.refuse(["config", "show"], "configuration exceeds the size limit")
    private_file(w.user_file, good)
    for mode in (0o640, 0o700):
        os.chmod(w.user_file, mode)
        w.refuse(["config", "deny", "reader"], "unsafe configuration path")
    os.chmod(w.user_file, 0o600)
    os.chmod(w.user_file.parent, 0o755)
    w.refuse(["config", "deny", "reader"], "unsafe configuration path")
    os.chmod(w.user_file.parent, 0o700)
    os.link(w.user_file, w.base / "second-link")
    w.refuse(["config", "deny", "reader"], "unsafe configuration path")
    (w.base / "second-link").unlink()
    saved = w.base / "saved"
    w.user_file.rename(saved)
    w.user_file.symlink_to(saved)
    w.refuse(["config", "deny", "reader"], "unsafe configuration path")
    w.user_file.unlink()
    saved.rename(w.user_file)
    # Restored: the next authorized edit persists.
    w.expect(["config", "deny", "reader"])
    require('"writer", "reader"' in w.user_file.read_text(), "restored edit did not persist")

    family_suite(work, binary, label)

    # A project target may not be the shared user directory.
    shared = World(work, binary, label + "-alias")
    shared.env["XDG_CONFIG_HOME"] = str(shared.project)
    private_dir(shared.project / "noko")
    (shared.project / ".noko").symlink_to(shared.project / "noko")
    shared.refuse(["config", "deny", "writer", *project], "unsafe configuration path")
    (shared.project / ".noko").unlink()
    w2 = World(work, binary, label + "-fallback", xdg=False)
    w2.expect(["config", "deny", "delete"])
    require(w2.user_file.exists(), "HOME fallback was not used")
    w2.env["XDG_CONFIG_HOME"] = ""
    w2.show('[plugin.exec]\ndenied_commands = ["delete"]\n')
    for value in ("relative", str(w2.base) + "/../x", str(w2.base) + "\\x"):
        w2.env["XDG_CONFIG_HOME"] = value
        w2.refuse(["config", "show"], "invalid configuration root")

    # Separate homes and projects do not share state.
    isolated = World(work, binary, label + "-isolated")
    isolated.show("[plugin.exec]\n")

    # Neighboring dispatch is unchanged: other plugin words reach the old fallback.
    for args in (["plugin"], ["plugin", "list"], ["plugin", "configure"]):
        result = subprocess.run([str(binary), *args], capture_output=True, text=True, timeout=60,
                                env=isolated.env, cwd=isolated.project)
        require("plugin config" not in result.stdout + result.stderr, f"{args} reached the new command")

    # Concurrent writers never lose a reported success.
    race = World(work, binary, label + "-race")
    children = {f"rule-{i}": subprocess.Popen([str(binary), "plugin", "config", "deny", f"rule-{i}"],
                                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                              env=race.env, cwd=race.project) for i in range(8)}
    stored = []
    for rule, child in children.items():
        out, err = child.communicate(timeout=60)
        if child.returncode == 0:
            stored.append(rule)
        else:
            require(child.returncode == 1 and err == "configuration changed, reload and retry\n" and out == "",
                    f"race: {child.returncode} {err!r}")
    require(stored, "no writer succeeded")
    text = race.user_file.read_text()
    require(sorted(re.findall(r'"(rule-\d)"', text)) == sorted(stored), f"lost or invented write: {text}")


def store_of(base):
    return base / ".noko" / "plugins"


def make_store(base):
    private_dir(base / ".noko")
    root = private_dir(store_of(base))
    for name in ("installed", "config", "state", "logs"):
        private_dir(root / name)
    private_file(root / ".registry.lock", "")
    return root


def tree_digest(manifest):
    """The historical tree digest, computed independently of production."""
    name = manifest.name.encode()
    data = manifest.read_bytes()
    mode = manifest.stat().st_mode & 0o777
    return hashlib.sha256(len(name).to_bytes(8, "big") + name + mode.to_bytes(4, "big") + b"f"
                          + len(data).to_bytes(8, "big") + data).hexdigest()


def install(w, ident="widget", version="1.0.0", registry="alpha", **over):
    """One synthetic verified installation in the user store."""
    root = store_of(w.home) if store_of(w.home).exists() else make_store(w.home)
    plugin = root / "installed" / ident
    if not plugin.exists():
        private_dir(plugin)
    manifest = plugin / "noko-plugin.toml"
    private_file(manifest, f"id='{ident}'\nname='Widget'\nversion='{version}'\n")
    record = {"enabled": True, "binary_digests": {}, "trust_tier": "Read", "id": ident,
              "installed_at": STAMP, "manifest_digest": hashlib.sha256(manifest.read_bytes()).hexdigest(),
              "root_path": str(plugin), "source_kind": "Installed",
              "source_uri": "https://example.invalid/widget", "updated_at": STAMP}
    record.update(over)
    private_file(root / "registry.json", json.dumps({"records": [record], "version": 1}) + "\n")
    if not (root / "verified-releases").exists():
        private_dir(root / "verified-releases")
    sidecar = {"record": record, "signature_sha256": DIGEST, "installed_dir_digest": tree_digest(manifest),
               "release_id": {"registry": registry, "plugin": ident, "version": version, "target": "any",
                              "artifact_sha256": DIGEST}}
    private_file(root / "verified-releases" / f"{ident}.json", json.dumps(sidecar))
    return sidecar


def receipts(w, kind):
    document = tomllib.loads(w.user_file.read_text())
    return document.get("plugin", {}).get("exec", {}).get(kind, [])


def config_dir_suite(work, binary, label):
    w = World(work, binary, label + "-configdir")
    for scope, base in (([], w.home), (["--scope", "project"], w.project)):
        for identifier in ("fixture", "a", "b-2", "a" * 63):
            wanted = f"{store_of(base)}/config/{identifier}\n"
            w.expect(["config-dir", identifier, *scope], out=wanted)
            before = snapshot(w.base)
            w.expect(["config-dir", identifier, *scope], out=wanted)
            require(snapshot(w.base) == before, "repeat discovery changed the store")
            require(not (store_of(base) / "config" / identifier).exists(), "the leaf was created")
        root = store_of(base)
        for name in ("", "installed", "config", "state", "logs"):
            require((root / name).stat().st_mode & 0o7777 == 0o700, f"mode of {name}")
        require((root / ".registry.lock").stat().st_mode & 0o7777 == 0o600, "lock mode")
        require(not (root / "registry.json").exists(), "discovery wrote an index")
    listed = w.run("list")
    require(listed.returncode == 0 and listed.stdout == "", f"lifecycle list: {listed!r}")

    # A partial or unsafe store and an unsafe leaf refuse and stay as they are.
    partial = World(work, binary, label + "-configdir-partial")
    private_dir(partial.home / ".noko")
    private_dir(store_of(partial.home))
    partial.refuse(["config-dir", "fixture"], "unsafe plugin storage")
    leaf = store_of(w.home) / "config" / "linked"
    leaf.symlink_to(w.base)
    w.refuse(["config-dir", "linked"], "unsafe plugin storage")
    leaf.unlink()


def consent_suite(work, binary, label):
    w = World(work, binary, label + "-consent")
    release = f"widget@1.0.0+sha256:{DIGEST}"
    sandbox = ["config", "set-sandbox", "false", "--release", release]
    restore = ["config", "set-sandbox", "true", "--release", release]
    egress = ["config", "set-egress", "--release", release]
    hosts = ["--allow-host", "B.Example.Test", "--allow-host", "a.example.test", "--allow-host", "b.example.test"]

    # Absent store. Refusals create nothing and discovery still works later.
    w.refuse(sandbox, SANDBOX_REFUSAL)
    w.refuse(restore, SANDBOX_MISSING)
    require(not store_of(w.home).exists(), "a refusal created a store")

    sidecar = install(w)
    root = store_of(w.home)
    # Host grammar and a changed release refuse before any lock exists.
    for bad in ("*.example.test", "10.0.0.1", "example.test.", "example.test:443", "https://example.test", "test"):
        w.refuse([*egress, "--allow-host", "a.example.test", "--allow-host", bad], "invalid egress host")
    w.refuse(["config", "set-sandbox", "false", "--release", release.replace("1.0.0", "1.0.0+build")],
             SANDBOX_REFUSAL)

    # Each evidence field is compared.
    path = root / "verified-releases" / "widget.json"
    for field, value in (("registry", ""), ("plugin", "other"), ("version", "1.0.1"), ("target", ""),
                         ("artifact_sha256", "f" * 64)):
        forged = json.loads(json.dumps(sidecar))
        forged["release_id"][field] = value
        private_file(path, json.dumps(forged))
        w.refuse(sandbox, SANDBOX_REFUSAL)
    for change in ({"signature_sha256": "0"}, {"extra": 1},
                   {"record": dict(sidecar["record"], updated_at="2025-01-03T03:04:05Z")}):
        private_file(path, json.dumps(dict(sidecar, **change)))
        w.refuse(sandbox, SANDBOX_REFUSAL)
    private_file(path, json.dumps(dict(sidecar, installed_dir_digest="f" * 64)))
    w.refuse(sandbox, "installed release changed since verification")
    path.unlink()
    w.refuse(sandbox, SANDBOX_REFUSAL)
    private_file(path, json.dumps(sidecar))
    manifest = root / "installed" / "widget" / "noko-plugin.toml"
    os.chmod(manifest, 0o400)
    w.refuse(sandbox, "installed release changed since verification")
    os.chmod(manifest, 0o700)
    w.refuse(sandbox, SANDBOX_REFUSAL)
    os.chmod(manifest, 0o600)
    private_file(root / "installed" / "widget" / "extra", "")
    w.refuse(sandbox, SANDBOX_REFUSAL)
    (root / "installed" / "widget" / "extra").unlink()
    for over in ({"enabled": False}, {"trust_tier": None}):
        install(w, **over)
        w.refuse(sandbox, SANDBOX_REFUSAL)
    install(w)

    # Any project registration shadows the user one, even a disabled one.
    shadow_root = make_store(w.project)
    record = dict(sidecar["record"], enabled=False, root_path=str(shadow_root / "installed" / "widget"))
    private_file(shadow_root / "registry.json", json.dumps({"records": [record], "version": 1}) + "\n")
    w.refuse(sandbox, "project plugin cannot receive execution approval")
    w.refuse([*egress, *hosts], "project plugin cannot receive execution approval")
    (shadow_root / "registry.json").unlink()

    # Project scope never edits consent, including revocations.
    for args in (sandbox, restore, [*egress, *hosts], [*egress, "--clear"]):
        w.refuse([*args, "--scope", "project"], PROJECT_REFUSAL)

    # Grants persist, reopen in fresh processes and replace their host set.
    w.expect(["config", "deny", "delete"])
    w.expect(sandbox)
    w.expect([*egress, *hosts])
    require(w.user_file.stat().st_mode & 0o7777 == 0o600, "config mode")
    digest = tree_digest(manifest)
    for kind, name, extra in (("unsandboxed_releases", "unsandboxed", {}),
                              ("egress_releases", "egress", {"egress_hosts": ["a.example.test", "b.example.test"]})):
        [entry] = receipts(w, kind)
        approved = entry.pop("approved_at")
        require(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z", approved), approved)
        require(entry == {"release_id": sidecar["release_id"], "installed_dir_digest": digest, "kind": name,
                          **extra}, f"{kind}: {entry}")
    shown = w.run("config", "show")
    require(shown.returncode == 0 and tomllib.loads(shown.stdout) == tomllib.loads(w.user_file.read_text()),
            f"show: {shown!r}")
    w.expect([*egress, "--allow-host", "c.example.test"])
    require([e["egress_hosts"] for e in receipts(w, "egress_releases")] == [["c.example.test"]], "hosts replaced")
    w.expect(["config", "deny", "remove all"])
    require(len(receipts(w, "unsandboxed_releases")) == 1 and len(receipts(w, "egress_releases")) == 1,
            "a denial edit lost receipts")

    # Project receipts are never imported.
    # Another owner sees none of these receipts, and receipts planted in that
    # owner's project layer are neither shown nor revocable.
    other = World(work, binary, label + "-consent-other")
    other.refuse(sandbox, SANDBOX_REFUSAL)
    other.refuse(restore, SANDBOX_MISSING)
    stored = w.user_file.read_text()
    private_dir(other.project / ".noko")
    private_file(other.project_file, stored[stored.index("[["):])
    other.show("[plugin.exec]\n")
    other.refuse(restore, SANDBOX_MISSING)
    other.refuse([*egress, "--clear"], EGRESS_MISSING)

    # Replacement across registry is refused.
    install(w, registry="beta")
    w.refuse(sandbox, "release approval conflicts with a stored approval")

    # Revocation needs only the receipt, after drift and even without a store.
    w.expect(restore)
    require(receipts(w, "unsandboxed_releases") == [] and len(receipts(w, "egress_releases")) == 1, "one kind")
    w.refuse(restore, SANDBOX_MISSING)
    shutil.rmtree(root)
    w.expect([*egress, "--clear"])
    require(receipts(w, "egress_releases") == [], "egress was not revoked")
    require(not root.exists(), "revocation created a store")
    w.refuse([*egress, "--clear"], EGRESS_MISSING)

    # Missing lock files do not appear after a preflight refusal.
    bare = World(work, binary, label + "-consent-bare")
    install(bare)
    private_dir(bare.user_file.parent.parent)
    private_dir(bare.user_file.parent)
    bare.refuse(restore, SANDBOX_MISSING)
    bare.refuse(["config", "set-sandbox", "false", "--release", release.replace("1.0.0", "2.0.0")], SANDBOX_REFUSAL)
    private_file(bare.user_file.parent / ".plugin-config.lock", "")
    os.chmod(bare.user_file.parent / ".plugin-config.lock", 0o644)
    bare.refuse(sandbox, "unsafe configuration path")
    (bare.user_file.parent / ".plugin-config.lock").unlink()
    private_file(store_of(bare.home) / ".release-transaction.lock", "")
    os.chmod(store_of(bare.home) / ".release-transaction.lock", 0o644)
    bare.refuse(sandbox, "unsafe plugin storage")
    os.chmod(store_of(bare.home) / ".release-transaction.lock", 0o600)
    private_file(store_of(bare.home) / ".installed-transaction.json", "{}")
    bare.refuse(sandbox, "plugin installation recovery is required")
    (store_of(bare.home) / ".installed-transaction.json").unlink()
    bare.expect(sandbox)


def release_arguments(version="1.0.0"):
    release = f"widget@{version}+sha256:{DIGEST}"
    return (["config", "set-sandbox", "false", "--release", release],
            ["config", "set-sandbox", "true", "--release", release],
            ["config", "set-egress", "--release", release])


def evidence_suite(work, binary, label):
    sandbox, restore, egress = release_arguments()

    # Refusals over an absent store leave discovery and the lifecycle usable.
    absent = World(work, binary, label + "-evidence-absent")
    absent.refuse(sandbox, SANDBOX_REFUSAL)
    absent.refuse([*egress, "--allow-host", "example.test"], EGRESS_REFUSAL)
    absent.refuse(restore, SANDBOX_MISSING)
    absent.refuse([*egress, "--clear"], EGRESS_MISSING)
    absent.expect(["config-dir", "widget"], out=f"{store_of(absent.home)}/config/widget\n")
    listed = absent.run("list")
    require((listed.returncode, listed.stdout, listed.stderr) == (0, "", ""), f"list after refusals: {listed!r}")

    # A linked, ambiguous, rewritten or unsafely stored installation is no evidence.
    w = World(work, binary, label + "-evidence")
    linked = private_dir(w.base / "linked")
    private_file(linked / "noko-plugin.toml", "id='widget'\nname='Widget'\nversion='1.0.0'\n")
    install(w, source_kind="Linked", root_path=str(linked), source_uri=linked.as_uri())
    w.refuse(sandbox, SANDBOX_REFUSAL)

    sidecar = install(w)
    root = store_of(w.home)
    index = root / "registry.json"
    good_index = index.read_text()
    record = sidecar["record"]
    private_file(index, json.dumps({"records": [record, record], "version": 1}) + "\n")
    w.refuse(sandbox, "invalid plugin registry document")
    private_file(index, good_index)

    manifest = root / "installed" / "widget" / "noko-plugin.toml"
    good_manifest = manifest.read_text()
    private_file(manifest, good_manifest.replace("Widget", "Gadget"))
    w.refuse(sandbox, SANDBOX_REFUSAL)
    manifest.unlink()
    elsewhere = w.base / "elsewhere.toml"
    private_file(elsewhere, good_manifest)
    manifest.symlink_to(elsewhere)
    w.refuse(sandbox, SANDBOX_REFUSAL)
    manifest.unlink()
    private_file(manifest, good_manifest)

    proof = root / "verified-releases" / "widget.json"
    os.chmod(proof, 0o644)
    w.refuse(sandbox, "unsafe plugin storage")
    os.chmod(proof, 0o600)
    os.link(proof, w.base / "second-proof")
    w.refuse(sandbox, "unsafe plugin storage")
    (w.base / "second-proof").unlink()
    proof.rename(w.base / "saved-proof")
    proof.symlink_to(w.base / "saved-proof")
    w.refuse(sandbox, "unsafe plugin storage")
    proof.unlink()
    (w.base / "saved-proof").rename(proof)
    os.chmod(proof.parent, 0o755)
    w.refuse(sandbox, "unsafe plugin storage")
    os.chmod(proof.parent, 0o700)

    # Competing releases are separate keys. Revoking one keeps the other.
    w.expect(sandbox)
    later, later_restore, _ = release_arguments("2.0.0")
    w.refuse(later, SANDBOX_REFUSAL)
    install(w, version="2.0.0")
    w.refuse(sandbox, SANDBOX_REFUSAL)
    w.expect(later)
    versions = [e["release_id"]["version"] for e in receipts(w, "unsandboxed_releases")]
    require(sorted(versions) == ["1.0.0", "2.0.0"], f"competing releases: {versions}")
    w.expect(restore)
    versions = [e["release_id"]["version"] for e in receipts(w, "unsandboxed_releases")]
    require(versions == ["2.0.0"], f"one release revoked: {versions}")
    w.expect(later_restore)

    # HOME as the working directory is one store, not a project shadow.
    same = World(work, binary, label + "-evidence-same")
    same.project = same.home
    install(same)
    same.expect(sandbox)
    require(len(receipts(same, "unsandboxed_releases")) == 1, "same directory grant")

    # Competing consent writers never lose or invent a reported success.
    race = World(work, binary, label + "-evidence-race")
    install(race)
    wanted = [sandbox] + [[*egress, "--allow-host", f"h{i}.example.test"] for i in range(6)]
    children = [subprocess.Popen([str(binary), "plugin", *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 text=True, env=race.env, cwd=race.project) for args in wanted]
    won = []
    for args, child in zip(wanted, children):
        out, err = child.communicate(timeout=60)
        if child.returncode == 0:
            require(out == "" and err == "", f"race success: {out!r} {err!r}")
            won.append(args)
        else:
            require(child.returncode == 1 and out == "" and err == "configuration changed, reload and retry\n",
                    f"race: {child.returncode} {err!r}")
    require(won, "no consent writer succeeded")
    require(len(receipts(race, "unsandboxed_releases")) == int(sandbox in won), "sandbox grant lost or invented")
    hosts = [e["egress_hosts"] for e in receipts(race, "egress_releases")]
    offered = [[args[-1]] for args in won if args != sandbox]
    require(len(hosts) == int(bool(offered)) and all(h in offered for h in hosts),
            f"egress grant lost or invented: {hosts} {offered}")


def main():
    faults = fault_controls.wanted("verify:plugin-owner-policy", [
        ("Lean false theorem", PURE / "proofs/PluginPolicy.lean", "end PluginPolicy"),
        *fault_controls.defines("PLUGINPOLICY_MUTANT", dict.fromkeys([*MUTANTS, *CONSENT_MUTANTS]), PURE),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    raven = ROOT / ".raven/raven"
    archive = ROOT / "vendor/hako/lib/libhako_sqlite.a"
    for prerequisite in (raven, archive):
        if not prerequisite.exists():
            sys.exit(f"missing prerequisite {prerequisite.relative_to(ROOT)}, run its mise task first")
    evidence = Path(tempfile.mkdtemp(prefix="plugin-owner-policy.", dir=ROOT / ".raven"))
    work = Path(os.path.realpath(tempfile.mkdtemp(prefix="plugin-owner-policy.", dir=scratch_root)))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, cwd=cwd or ROOT)
        text = log.read_text(errors="replace")
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if (result.returncode != 0) != expect_fail:
            raise RuntimeError(f"{name} failed, log {log.relative_to(ROOT)}:\n{text[-3000:]}")
        return text

    # The release aggregate runs this task exactly once. tomllib rejects duplicate keys.
    tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
    require(tasks["test"]["depends"].count("verify:plugin-owner-policy") == 1, "test aggregate wiring")

    # Package boundaries.
    deps= ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def boundary(name, entry, require_dirs, forbid):
        flags = [x for d in require_dirs for x in ("--require", d)] + [x for d in forbid for x in ("--forbid", d)]
        run("deps-" + name, [sys.executable, "-B", deps, entry, *flags])

    outer = ["vendor", "odin/cmd", "odin/adapter", "odin/runhost", "odin/runstore", "odin/flowapi", "odin/aicli"]
    boundary("pure", PURE, [], [*outer, "odin/pluginpolicy/local", "odin/plugincli"])
    boundary("store", STORE, ["odin/pluginpolicy", "odin/pluginregistry/local"], [*outer, "odin/plugincli"])
    boundary("cli", CLI, ["odin/pluginpolicy", "odin/pluginpolicy/local", "odin/pluginregistry/local"], outer)
    boundary("consumer", TESTS / "consumer", ["odin/pluginpolicy/local"], [*outer, "odin/plugincli"])
    boundary("noko", ROOT / "odin/cmd/noko", ["odin/plugincli"], [])
    boundary("replay", TESTS / "replay", ["odin/pluginpolicy/local", "vendor/raven/quint-odin"], ["odin/plugincli", "odin/cmd"])

    # The three exact `plugin` owners sit together in the dispatcher.
    fault = dispatch_fault((ROOT / "odin/cmd/noko/main.odin").read_text())
    require(fault is None, fault)

    # No launcher, network or fixture values in production sources.
    for package in (PURE, STORE, CLI):
        for source in sorted(package.glob("*.odin")):
            if source.name.endswith("_test.odin"):
                continue
            code = "\n".join(line.split("//")[0] for line in source.read_text().splitlines())
            for word in ("posix.exec", "posix.fork", "posix.posix_spawn", "posix.system", "posix.popen", "posix.socket",
                         "posix.connect", "core:net", "core:os/os2", "fixture", "example.test", DIGEST):
                require(word not in code, f"{source.name} uses {word}")
            if package == PURE:
                require("core:sys" not in code and "foreign" not in code, f"{source.name} is not pure")

    # Lean.
    lean = PURE / "proofs/PluginPolicy.lean"
    source = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for word in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + word + r"\b", source) is None, "proof uses " + word)
    run("lean", [raven, "lean", "prove", lean])
    if faults:
        false_copy = work / "PluginPolicyFalse.lean"
        false_copy.write_text(lean.read_text().replace(
            "end PluginPolicy", "example : authorized .project (.auto true) = true := by decide\n\nend PluginPolicy"))
        run("lean-false", [raven, "lean", "prove", false_copy], expect_fail=True)

    # Native tests with exact counts.
    for mode in check_modes.select(("none", "speed")):
        suites = (("pure", PURE, [], 10), ("store", STORE, [], 8),
                  ("store-faults", STORE, ["-define:PLUGINPOLICY_FAULTS=true"], 10), ("cli", CLI, [], 2))
        for label, package, defines, count in suites:
            fixture = private_dir(work / f"unit-{label}-{mode}")
            private_dir(fixture / ".raven")
            text = run(f"unit-{label}-{mode}", [
                "odin", "test", package, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-define:ODIN_TEST_THREADS=1", *defines, f"-out:{work}/test-{label}-{mode}"], cwd=fixture)
            require(f"Finished {count} tests" in text, f"{label}: expected {count} tests")

        consumer = work / f"consumer-{mode}"
        run(f"consumer-build-{mode}", ["odin", "build", TESTS / "consumer", "-vet", f"-o:{mode}", f"-out:{consumer}"])
        roots = private_dir(work / f"consumer-roots-{mode}")
        base, project = private_dir(roots / "xdg"), private_dir(roots / "work")
        text = run(f"consumer-run-{mode}", [consumer, base, project])
        require(text == "[plugin.exec]\n\n", f"consumer output {text!r}")

    probe = run("private-probe", ["odin", "check", TESTS / "private_probe"], expect_fail=True)
    for name in ("publish", "parse_document", "render_document", "open_dir", "commit_release", "write_change",
                 "gather", "lock_transaction"):
        require(re.search(rf"'{name}' is not exported", probe), f"{name} is reachable or failed differently")

    # Quint and production replay.
    run("quint-check", [raven, "quint", "check", MODEL])
    traces_dir = private_dir(work / "traces")
    run("quint-witnesses", ["quint", "test", MODEL, "--main=plugin_owner_policy", "--backend", "rust",
                            "--match", "_run$", "--seed=12345", "--out-itf", f"{traces_dir}/{{test}}.itf.json"])
    witnesses = {}
    for name in WITNESSES:
        found = sorted(traces_dir.glob(name + "*.itf.json"))
        require(found, f"witness {name} has no trace")
        witnesses[name] = found[0]
    traces = list(witnesses.values())
    for seed in range(1, SEEDS + 1):
        target = traces_dir / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--main=plugin_owner_policy", "--backend", "rust",
                                   "--invariant", "safe", "--max-steps", str(STEPS), "--max-samples", "1",
                                   "--seed", str(seed), "--out-itf", target])
        traces.append(target)

    def replay_at(name, binary, inputs, expect_fail=False):
        fixture = private_dir(work / name)
        private_dir(fixture / ".raven")
        return run(name, [binary, *inputs], expect_fail=expect_fail, cwd=fixture)

    clean = work / "replay-clean"
    run("replay-build", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    require("leaks=0 bad_frees=0" in replay_at("replay", clean, traces), "replay did not report clean memory")
    for mutant, (witness, field) in MUTANTS.items() if faults else ():
        binary = work / f"replay-{mutant}"
        run(f"replay-build-{mutant}", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(),
                                       f"-define:PLUGINPOLICY_MUTANT={mutant}", f"-out:{binary}"])
        text = replay_at(f"replay-control-{mutant}", binary, [witnesses[witness]], expect_fail=True)
        require(f"field {field}" in text, f"mutant {mutant} did not fail on {field}")
    if faults:
        replay_at("replay-final", clean, traces)

    # Release consent, with the same clean, control and clean order.
    run("consent-check", [raven, "quint", "check", CONSENT_MODEL])
    consent_dir = private_dir(work / "consent-traces")
    run("consent-witnesses", ["quint", "test", CONSENT_MODEL, "--main=plugin_consent", "--backend", "rust",
                              "--match", "_run$", "--seed=12345", "--out-itf", f"{consent_dir}/{{test}}.itf.json"])
    consent = {}
    for name in CONSENT_WITNESSES:
        found = sorted(consent_dir.glob(name + "*.itf.json"))
        require(found, f"witness {name} has no trace")
        consent[name] = found[0]
    consent_traces = list(consent.values())
    for seed in range(1, SEEDS + 1):
        target = consent_dir / f"seed-{seed}.itf.json"
        run(f"consent-seed-{seed}", ["quint", "run", CONSENT_MODEL, "--main=plugin_consent", "--backend", "rust",
                                     "--invariant", "safe", "--max-steps", str(STEPS), "--max-samples", "1",
                                     "--seed", str(seed), "--out-itf", target])
        consent_traces.append(target)
    consent_clean = work / "consent-clean"
    run("consent-build", ["odin", "build", TESTS / "replay_consent", "-vet", check_modes.tool(), f"-out:{consent_clean}"])
    require("leaks=0 bad_frees=0" in replay_at("consent-replay", consent_clean, consent_traces),
            "consent replay did not report clean memory")
    for mutant, (witness, field) in CONSENT_MUTANTS.items() if faults else ():
        binary = work / f"consent-{mutant}"
        run(f"consent-build-{mutant}", ["odin", "build", TESTS / "replay_consent", "-vet", check_modes.tool(),
                                        f"-define:PLUGINPOLICY_MUTANT={mutant}", f"-out:{binary}"])
        text = replay_at(f"consent-control-{mutant}", binary, [consent[witness]], expect_fail=True)
        require(f"field {field}" in text, f"mutant {mutant} did not fail on {field}")
    if faults:
        replay_at("consent-final", consent_clean, consent_traces)

    # The linked command in both modes.
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"noko-{mode}"
        run(f"noko-build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,plugincli,pluginpolicy,pluginpolicy_local,"
                                   "pluginregistry,pluginregistry_local",
                                   f"-o:{mode}", f"-out:{binary}"])
        cli_suite(work, binary, f"cli-{mode}")
        config_dir_suite(work, binary, f"cli-{mode}")
        consent_suite(work, binary, f"cli-{mode}")
        evidence_suite(work, binary, f"cli-{mode}")
        print("cli", mode, "passed", flush=True)

    print("plugin owner policy check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    main()
