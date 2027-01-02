"""Exercise per-checkout output links and safe migration in disposable trees."""
import hashlib
import os
import re
from pathlib import Path
import subprocess
import tempfile
import tomllib
import unittest
from unittest.mock import patch

CHECKOUT = Path(__file__).resolve().parents[1]
CLI = CHECKOUT / "bin/raven"
PIN = "9c689bf12b316b184138447ec91661d797d20ef4"


def checkout_dir(project, root):
    canonical = project.resolve(strict=True)
    slug = re.sub(r"[^A-Za-z0-9_.-]+", "-", canonical.name)[:64].strip(".-") or "project"
    digest = hashlib.sha256(os.fsencode(canonical)).hexdigest()[:16]
    return root.resolve() / f"{slug}-{digest}"


def command(project, *action, root=None):
    env = os.environ.copy()
    if root is not None:
        env["RAVEN_BUILD_ROOT"] = str(root)
    result = subprocess.run([CLI, *action, "--project", project], env=env,
                            cwd=project.parent, capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise ValueError(f"{result.args} exited {result.returncode}: {result.stderr}")
    return result.stdout.rstrip("\n")


def configured_dir(project):
    return Path(command(project, "builds", "path"))


def active_home(project):
    return Path(command(project, "home"))


def prepare(project, root=None, *, migrate=False):
    command(project, "builds", "migrate" if migrate else "prepare", root=root)


class BuildPaths(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="build paths ")
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name).resolve()
        self.root = base / "external volume"
        self.project = base / "one" / "same"
        self.project.mkdir(parents=True)
        self.local = self.project / ".raven"
        self.target = checkout_dir(self.project, self.root)

    def test_pinned_sources(self):
        """Raven comes only from the submodule: nothing of it is tracked, and the links lead there."""
        checkout = Path(__file__).resolve().parents[1]
        self.assertTrue((checkout / "vendor/raven/cli/main.odin").is_file())
        self.assertFalse(os.path.lexists(checkout / "cli"))
        links = {"ir": "vendor/raven/ir", "quint-odin": "vendor/raven/quint-odin"}
        links |= {f"lean-odin/{n}": f"../vendor/raven/lean-odin/{n}"
                  for n in ("Audit.lean", "runtime.c")}
        for link, target in links.items():
            with self.subTest(link=link):
                self.assertEqual(os.readlink(checkout / link), target)
                self.assertTrue((checkout / link).exists())
        for obsolete in ("audit_axioms.py", "bindings.py"):
            self.assertFalse(os.path.lexists(checkout / "lean-odin" / obsolete))
        self.assertEqual(subprocess.check_output(["git", "ls-files", "--stage", "vendor/raven"],
                                                 cwd=checkout, text=True).strip(),
                         f"160000 {PIN} 0\tvendor/raven")
        self.assertEqual(subprocess.check_output(["git", "rev-parse", "HEAD"],
                                                 cwd=checkout / "vendor/raven", text=True).strip(), PIN)
        tracked = subprocess.run(["git", "ls-files", "--", *links, "cli", ".riela", "lean-odin/runtime.c"], cwd=checkout, check=True, capture_output=True, text=True)
        self.assertEqual(tracked.stdout, "")

    def test_cli_build_tracks_upstream_sources(self):
        self.maxDiff = None
        checkout = Path(__file__).resolve().parents[1]
        vendor = checkout / "vendor/raven"
        pinned = subprocess.check_output(["git", "show", f"{PIN}:mise.toml"],
                                         cwd=vendor, text=True)
        upstream = tomllib.loads(pinned)["tasks"]["build:raven"]["sources"]
        with (checkout / "mise.toml").open("rb") as manifest:
            local = tomllib.load(manifest)["tasks"]["build:raven"]["sources"]
        with (vendor / "mise.toml").open("rb") as manifest:
            self.assertEqual(tomllib.load(manifest)["tasks"]["build:raven"]["sources"], upstream)
        self.assertTrue(upstream)
        self.assertIn("vendor/raven/formal/*.odin", local)
        self.assertEqual(local, [f"vendor/raven/{source}" for source in upstream])

    def test_unconfigured_local_output_is_preserved(self):
        self.local.mkdir()
        (self.local / "sentinel").write_text("keep")
        home = self.root / "home"
        with patch.dict(os.environ, {"HOME": str(home), "XDG_CONFIG_HOME": str(home / "config"),
                                     "RAVEN_BUILD_ROOT": ""}):
            target = configured_dir(self.project)
            prepare(self.project)
            self.assertFalse(self.local.is_symlink())
            self.assertEqual(active_home(self.project), self.local)
            self.assertEqual((self.local / "sentinel").read_text(), "keep")
            self.assertFalse(target.exists())

    def test_checkout_identity(self):
        other = self.project.parents[1] / "two" / "same"
        other.mkdir(parents=True)
        alias = other.parent / "alias"
        alias.symlink_to(self.project)
        for project in (alias, other, self.project):
            prepare(project, self.root)
        digest = hashlib.sha256(os.fsencode(self.project)).hexdigest()[:16]
        self.assertEqual(self.local.resolve(), self.root / f"same-{digest}")
        self.assertEqual(checkout_dir(alias, self.root), self.target)
        self.assertNotEqual((other / ".raven").resolve(), self.target)
        self.assertEqual((alias / "_apalache-out").resolve(), self.target / "_apalache-out")

    def check_move(self):
        for name in (".raven", "_apalache-out"):
            p = self.project / name
            p.mkdir()
            (p / "old").write_text(name)
            (p / "ref").symlink_to("old")
            if hasattr(os, "mkfifo"):
                os.mkfifo(p / "fifo")
        with self.assertRaises(ValueError):
            prepare(self.project, self.root)
        self.assertFalse(self.local.is_symlink())
        prepare(self.project, self.root, migrate=True)
        prepare(self.project, self.root, migrate=True)
        for name in (".raven", "_apalache-out"):
            p = self.project / name
            self.assertTrue(p.is_symlink())
            self.assertTrue((p / "ref").is_symlink())
            self.assertEqual((p / "ref").read_text(), name)
            if hasattr(os, "mkfifo"):
                self.assertTrue((p / "fifo").is_fifo())

    def test_explicit_config_rejects_local_output_without_mutation(self):
        config = self.root / "config/raven/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text(f'[build]\nbuild-dir = "{self.root}/outputs"\n')
        self.local.mkdir()
        (self.local / "sentinel").write_text("keep")
        with patch.dict(os.environ, {"XDG_CONFIG_HOME": str(config.parent.parent),
                                      "RAVEN_BUILD_ROOT": ""}):
            target = configured_dir(self.project)
            with self.assertRaisesRegex(ValueError, "conflicts"):
                prepare(self.project)
            self.assertEqual(active_home(self.project), self.local)
            self.assertFalse(target.exists())
            self.assertEqual((self.local / "sentinel").read_text(), "keep")

    def test_explicit_live_setup_is_idempotent(self):
        config = self.root / "config/raven/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text(f'[build]\nbuild-dir = "{self.root}/outputs"\n')
        with patch.dict(os.environ, {"XDG_CONFIG_HOME": str(config.parent.parent),
                                     "RAVEN_BUILD_ROOT": ""}):
            target = configured_dir(self.project)
            self.assertEqual(active_home(self.project), target)
            self.assertFalse(target.exists())
            self.assertFalse(self.local.exists())
            prepare(self.project)
            (self.local / "sentinel").write_text("keep")
            (self.project / "_apalache-out" / "sentinel").write_text("paired")
            prepare(self.project)
            self.assertEqual(active_home(self.project), target)
            self.assertEqual((self.local / "sentinel").read_text(), "keep")
            self.assertEqual((self.project / "_apalache-out" / "sentinel").read_text(), "paired")

    def test_move(self):
        self.check_move()

    def test_nonempty_destination(self):
        self.local.mkdir()
        self.target.mkdir(parents=True)
        for p in (self.local, self.target):
            (p / "old").write_text(str(p))
        with self.assertRaises(ValueError):
            prepare(self.project, self.root, migrate=True)
        for p in (self.local, self.target):
            self.assertEqual((p / "old").read_text(), str(p))

    def test_custom_link_and_invalid_inputs(self):
        self.local.write_text("preserve")
        with self.assertRaises(ValueError):
            prepare(self.project, self.root, migrate=True)
        self.assertEqual(self.local.read_text(), "preserve")
        self.local.unlink()
        with self.assertRaises(ValueError):
            prepare(self.project, self.local)
        custom = self.root / "custom"
        self.local.symlink_to(custom)
        with self.assertRaises(ValueError):
            prepare(self.project, self.root)
        custom.mkdir(parents=True)
        (custom / "sentinel").write_text("keep")
        with self.assertRaises(ValueError):
            prepare(self.project, self.root)
        self.assertTrue(self.local.is_symlink())
        self.assertEqual(self.local.resolve(), custom)
        self.assertEqual((custom / "sentinel").read_text(), "keep")
        self.assertFalse(os.path.lexists(self.project / "_apalache-out"))
        self.assertFalse(self.target.exists())
        with self.assertRaises(ValueError):
            prepare(self.project, self.root, migrate=True)
        self.assertEqual(self.local.resolve(), custom)


if __name__ == "__main__":
    unittest.main()
