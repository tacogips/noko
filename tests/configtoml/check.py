"""Drive the built noko executable through the default config.toml commands.

usage: check.py WORK_DIR NOKO [NOKO...]

Every binary runs offline with a synthetic private HOME and ambient secret
canaries. Nothing outside WORK_DIR is read or written.
"""
import json
import os
import pathlib
import subprocess
import sys

SECRET = "sk-SENTINEL-configtoml-secret-0123456789"
failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


class Env:
    def __init__(self, base, binary):
        self.bin = str(pathlib.Path(binary).resolve())
        base.mkdir(mode=0o700)
        self.base = pathlib.Path(os.path.realpath(base))
        self.home = self.base / "home dir"
        self.home.mkdir(mode=0o700)
        self.xdg = None
        self.path = self.home / ".config" / "noko" / "config.toml"

    def run(self, *args, **extra):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "ANTHROPIC_API_KEY": SECRET,
               "NOKO_CONFIG": str(self.base / "ambient.toml")}
        if self.xdg is not None:
            env["XDG_CONFIG_HOME"] = str(self.xdg)
        env.update(extra)
        res = subprocess.run([self.bin, "config", *args], capture_output=True, text=True,
                             timeout=60, env=env, cwd=self.base)
        check(SECRET not in res.stdout + res.stderr, f"{args}: echoed a secret")
        return res

    def json(self, code, *args):
        res = self.run(*args)
        check(res.returncode == code, f"{args}: exit {res.returncode}", repr(res))
        try:
            return json.loads(res.stdout)
        except ValueError:
            check(False, f"{args}: not JSON", repr(res))
            return {}

    def write(self, text, mode=0o600):
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(self.path.parent, 0o700)
        if self.path.is_symlink() or self.path.exists():
            self.path.unlink()
        self.path.write_bytes(text.encode() if isinstance(text, str) else text)
        os.chmod(self.path, mode)


def suite(e):
    default_db = f"{e.home}/.noko/nokoapp/sessions/runtime-message-log.sqlite"

    # ---- absent file: defaults, no effects ----
    res = e.run("path")
    check(res.returncode == 0 and res.stdout == f"{e.path}\n" and not res.stderr, "path text", repr(res))
    doc = e.json(0, "path", "--output", "json")
    check(doc == {"path": str(e.path), "source": "home", "exists": False}, "path json", str(doc))
    res = e.run("validate")
    check(res.returncode == 0 and res.stdout == f"valid (using defaults; {e.path} does not exist)\n",
          "validate absent", repr(res))
    res = e.run("show")
    check(res.returncode == 0 and res.stdout == f"# {e.path} does not exist; using defaults\n", "show absent", repr(res))
    doc = e.json(0, "show", "--output=json")
    check(doc == {"path": str(e.path), "exists": False, "config": {}}, "show absent json", str(doc))
    doc = e.json(0, "show", "--effective", "--output", "json")
    check(doc.get("paths", {}).get("database") == default_db and doc.get("plugin_catalog", {}).get("keys") == [],
          "effective defaults", str(doc))
    res = e.run("show", "--effective")
    check(res.returncode == 0 and f'database = "{default_db}"' in res.stdout, "effective toml", repr(res))
    check(os.listdir(e.home) == [], "reading an absent file created something")

    # ---- usage rejections touch nothing ----
    for args in (["path", "--force"], ["show", "--output", "text"], ["path", "--output"],
                 ["path", "--output", "text", "--output", "json"], ["validate", "extra"],
                 ["set", "paths.database"], ["path", "--help", "extra"], ["path", "--profile", "dev"]):
        res = e.run(*args)
        check(res.returncode == 2 and res.stdout == "", f"usage rejection {args}", repr(res))
    for args in (["set", "paths.unknown", "/x/y"], ["set", "paths.database", ""],
                 ["set", "paths.database", "relative.db"], ["set", "plugin.catalog.url", "http://example.com"]):
        doc = e.json(2, *args, "--output", "json")
        check(doc.get("updated") is False and doc.get("error") == "invalid_value", f"refused {args}", str(doc))
    check(os.listdir(e.home) == [], "refused commands wrote HOME")

    # ---- locator ----
    res = e.run("path", XDG_CONFIG_HOME="relative")
    check(res.returncode == 2 and res.stdout == "", "relative XDG", repr(res))
    res = e.run("validate", HOME="relative")
    check(res.returncode == 2, "relative HOME", repr(res))
    res = e.run("path", XDG_CONFIG_HOME=str(e.base / "xdg"))
    check(res.returncode == 0 and res.stdout == f"{e.base}/xdg/noko/config.toml\n", "XDG path", repr(res))
    res = e.run("path", XDG_CONFIG_HOME="")
    check(res.stdout == f"{e.path}\n", "empty XDG uses HOME", repr(res))

    # ---- init, set and persistence ----
    doc = e.json(0, "init", "--output", "json")
    check(doc == {"initialized": True, "path": str(e.path), "source": "home", "forced": False}, "init", str(doc))
    check(e.path.stat().st_mode & 0o7777 == 0o600 and e.path.parent.stat().st_mode & 0o777 == 0o700,
          "init creates private file and directory")
    template = e.path.read_text()
    check(template.startswith("# Noko configuration (mode 0600)\n\n[paths]\n")
          and f'database = "{default_db}"\n' in template, "template", template)
    check(e.run("show").stdout == template, "show prints the persisted text")
    doc = e.json(1, "init", "--output", "json")
    check(doc.get("error") == "already_exists" and e.path.read_text() == template, "init keeps an existing file")
    res = e.run("validate")
    check(res.returncode == 0 and res.stdout == f"valid: {e.path}\n", "validate present", repr(res))

    e.write("[media.tools]\nkeep = 'yes'\n")
    res = e.run("set", "tools.git_executable", "/usr/bin/git")
    check(res.returncode == 0 and res.stdout == f"updated tools.git_executable in {e.path}\n", "set", repr(res))
    doc = e.json(0, "set", "paths.database", "/tmp/x/noko.sqlite", "--output", "json")
    check(doc.get("effective", {}).get("paths", {}).get("database") == "/tmp/x/noko.sqlite", "set effective", str(doc))
    shown = e.json(0, "show", "--output", "json")
    check(shown == {"media": {"tools": {"keep": "yes"}}, "paths": {"database": "/tmp/x/noko.sqlite"},
                    "tools": {"git_executable": "/usr/bin/git"}}, "persisted and preserved", str(shown))
    check(e.run("set", "tools.git_executable", "").returncode == 0, "clear optional")
    check(e.json(0, "show", "--effective", "--output", "json")["paths"]["git_executable"] is None, "cleared")
    check(e.path.stat().st_mode & 0o7777 == 0o600, "set keeps mode 0600")
    check(sorted(os.listdir(e.path.parent)) == ["config.toml"], "no temporary files remain")

    # ---- inadmissible files ----
    for name, content, mode, kind in (
            ("syntax", "[paths\nbad", 0o600, "toml_syntax"),
            ("loose", "", 0o644, "insecure_permissions"),
            ("utf8", b"a = '\xff'", 0o600, "invalid_utf8"),
            ("unknown", "[paths]\nnope = '/x'\n", 0o600, "unknown_field"),
            ("large", "#" * (1024 * 1024 + 1), 0o600, "unreadable"),
    ):
        e.write(content, mode)
        before = e.path.read_bytes()
        doc = e.json(1, "validate", "--output", "json")
        check([x.get("kind") for x in doc.get("errors", [])] == [kind] and doc.get("valid") is False,
              f"{name}: kind", str(doc))
        res = e.run("show", "--effective")
        check(res.returncode == 1 and res.stdout == "" and str(e.path) in res.stderr, f"{name}: show", repr(res))
        check(e.run("path").returncode == 0, f"{name}: path still works")
        doc = e.json(1, "set", "paths.database", "/tmp/x/noko.sqlite", "--output", "json")
        check(doc.get("error") == "config_error", f"{name}: set refused", str(doc))
        check(e.run("init").returncode == 1 and e.path.read_bytes() == before, f"{name}: untouched")
        # Text mode reports each refusal on stderr only.
        for args, start in ((["validate"], f"invalid configuration at {e.path}: "),
                            (["set", "paths.database", "/tmp/x/noko.sqlite"],
                             "refusing to mutate invalid configuration"),
                            (["init"], "configuration file already exists")):
            res = e.run(*args)
            check(res.returncode == 1 and res.stdout == "" and res.stderr.startswith(start),
                  f"{name}: text refusal {args[0]}", repr(res))
        check(e.path.read_bytes() == before, f"{name}: untouched after text refusals")

    # ---- refusals never repeat file contents or values ----
    # e.run fails the check when the secret reaches stdout or stderr.
    for content in (f"token = {SECRET}", f"[paths]\nnope = '{SECRET}'\n", f"[paths]\ndatabase = '{SECRET}'\n"):
        e.write(content)
        for args in (["validate"], ["validate", "--output=json"], ["show"], ["show", "--effective"],
                     ["set", "tools.git_executable", "/usr/bin/git"]):
            check(e.run(*args).returncode == 1, f"secret file refused {args}")
    check(e.run("init", "--force").returncode == 0 and e.run("validate").returncode == 0, "force repairs")
    before = e.path.read_bytes()
    for key, value in (("plugin.catalog.url", f"https://user:{SECRET}@example.com/"),
                       ("paths.database", SECRET), ("sandbox.default_container.runtime", SECRET)):
        for mode in ("text", "json"):
            check(e.run("set", key, value, f"--output={mode}").returncode == 2, f"secret value refused {key} {mode}")
    check(e.path.read_bytes() == before, "secret values were written")

    # ---- large but admissible files render without truncation ----
    e.write("[extra]\n" + "".join(f"k{i} = '{'v' * 80}'\n" for i in range(9000)))
    shown = e.json(0, "show", "--output", "json")
    check(len(shown.get("extra", {})) == 9000, "large file renders completely")

    # ---- links are never followed or replaced ----
    target = e.base / "target.toml"
    target.write_bytes(b"keep-me")
    os.chmod(target, 0o600)
    for make in ("symlink", "hardlink"):
        e.path.unlink()
        (os.symlink if make == "symlink" else os.link)(target, e.path)
        doc = e.json(1, "validate", "--output", "json")
        check([x.get("kind") for x in doc.get("errors", [])] == ["symlink_or_hardlink"], f"{make}: kind", str(doc))
        doc = e.json(1, "init", "--force", "--output", "json")
        check(doc.get("error") == "inadmissible_target", f"{make}: force refused", str(doc))
        check(target.read_bytes() == b"keep-me", f"{make}: target untouched")

    # ---- profile mode is unchanged and independent of the default file ----
    profiles = e.base / "profiles"
    profiles.mkdir(mode=0o700)
    os.chmod(profiles, 0o700)
    selector = ["--profile-dir", str(profiles), "--profile", "dev"]
    res = e.run("path", *selector)
    check(res.returncode == 0 and res.stdout == f"{profiles}/dev/settings\n", "profile path", repr(res))
    check(e.run("init", *selector).returncode == 0, "profile init")
    check(e.run("init", "--force", *selector).returncode == 2, "profile mode refuses --force")
    res = e.run("--help")
    check(res.returncode == 0 and res.stdout.startswith("usage: noko config ") and "config.toml" in res.stdout,
          "help names both modes", repr(res))


# Every allowlisted key with a value and where the effective JSON reports it.
SET_CASES = (
    ("paths.database", "/tmp/k/noko.sqlite", ("paths", "database")),
    ("paths.artifact_root", "/tmp/k/artifacts", ("paths", "artifact_root")),
    ("paths.event_root", "/tmp/k/events", ("paths", "event_root")),
    ("paths.web_auth_root", "/tmp/k/web-auth", ("paths", "web_auth_root")),
    ("plugin.catalog.url", "https://example.com/catalog", ("plugin_catalog", "url")),
    ("tools.git_executable", "/usr/bin/git", ("paths", "git_executable")),
    ("tools.voice_helper_path", "/tmp/k/voice", ("paths", "voice_helper_path")),
    ("sandbox.default_container.profile", "dev", ("paths", "default_container", "profile")),
    ("sandbox.default_container.runtime", "podman", ("paths", "default_container", "runtime")),
    ("sandbox.default_container.image", "example/image:1", ("paths", "default_container", "image")),
)


def lookup(doc, where):
    for name in where:
        doc = doc.get(name) if isinstance(doc, dict) else None
    return doc


def keys_and_locations(e):
    # ---- every allowlisted key persists, and only optional keys clear ----
    for key, value, where in SET_CASES:
        doc = e.json(0, "set", key, value, "--output=json")
        check(lookup(doc.get("effective"), where) == value, f"set {key}", str(doc))
    shown = e.json(0, "show", "--effective", "--output=json")
    for key, value, where in SET_CASES:
        check(lookup(shown, where) == value, f"persisted {key}", str(shown))
    for key, value, where in SET_CASES:
        required = key.startswith("paths.")
        res = e.run("set", key, "")
        check(res.returncode == (2 if required else 0), f"clear {key}", repr(res))
        now = e.json(0, "show", "--effective", "--output=json")
        check(lookup(now, where) == (value if required else None), f"after clearing {key}", str(now))

    # ---- XDG selects the file for writes and HOME stays untouched ----
    home_before = e.path.read_bytes()
    e.xdg = e.base / "xdg config"
    located = e.xdg / "noko" / "config.toml"
    doc = e.json(0, "init", "--output=json")
    check(doc == {"initialized": True, "path": str(located), "source": "xdg", "forced": False}, "XDG init", str(doc))
    check(e.run("set", "tools.git_executable", "/usr/bin/git").returncode == 0, "XDG set")
    check('git_executable = "/usr/bin/git"' in located.read_text() and e.path.read_bytes() == home_before,
          "XDG writes only the XDG file")

    # ---- a shared noko directory is readable but never written ----
    os.chmod(located.parent, 0o755)
    before = located.read_bytes()
    check(e.run("validate").returncode == 0, "shared parent still reads")
    doc = e.json(1, "init", "--force", "--output=json")
    check(doc.get("error") == "inadmissible_target", "shared parent refuses init", str(doc))
    doc = e.json(1, "set", "tools.git_executable", "", "--output=json")
    check(doc.get("updated") is False and doc.get("error") == "config_error", "shared parent refuses set", str(doc))
    check(located.read_bytes() == before and sorted(os.listdir(located.parent)) == ["config.toml"],
          "shared parent untouched")
    os.chmod(located.parent, 0o700)

    # ---- a linked parent directory is refused ----
    alias = e.base / "alias"
    os.symlink(e.xdg, alias)
    e.xdg = alias
    doc = e.json(1, "validate", "--output=json")
    check([x.get("kind") for x in doc.get("errors", [])] == ["symlink_or_hardlink"], "linked parent kind", str(doc))
    doc = e.json(1, "init", "--force", "--output=json")
    check(doc.get("error") == "inadmissible_target" and located.read_bytes() == before,
          "linked parent refuses init", str(doc))
    e.xdg = None

    # ---- a dangling link is reported and never created through ----
    missing = e.base / "missing.toml"
    e.path.unlink()
    os.symlink(missing, e.path)
    check(e.json(0, "path", "--output=json").get("exists") is True, "dangling link exists")
    doc = e.json(1, "validate", "--output=json")
    check([x.get("kind") for x in doc.get("errors", [])] == ["symlink_or_hardlink"], "dangling kind", str(doc))
    doc = e.json(1, "init", "--output=json")
    check(doc.get("error") == "inadmissible_target", "dangling refuses init", str(doc))
    check(e.run("set", "tools.git_executable", "/usr/bin/git").returncode == 1, "dangling refuses set")
    check(e.path.is_symlink() and not missing.exists(), "dangling target never created")


def main():
    work = pathlib.Path(sys.argv[1])
    work.mkdir(mode=0o700, parents=True, exist_ok=True)
    for index, binary in enumerate(sys.argv[2:]):
        suite(Env(work / f"run{index}", binary))
        keys_and_locations(Env(work / f"keys{index}", binary))
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures or len(sys.argv) < 3 else 0)


main()
